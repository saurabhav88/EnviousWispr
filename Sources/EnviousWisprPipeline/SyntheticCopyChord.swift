import AppKit
import Carbon.HIToolbox
import CoreGraphics
import EnviousWisprCore
import EnviousWisprServices

/// Posts one Command+C at a named process, and derives which key that actually is (#2465).
///
/// **Live mechanics only, no decisions.** Every question of whether a copy SHOULD be attempted is
/// answered by `SelectionAcquisition` before anything here runs. This file is the half that cannot
/// be unit-tested — it talks to the window server — so it is kept small enough to read, and Live UAT
/// is its proof, the same split `SelectionReader` and `PasteService` already keep.
///
/// **The one thing to know before editing: the chord is BRACKETED by explicit `flagsChanged`
/// events, and dropping that brackets nothing and breaks the whole machine.** Setting
/// `kCGEventFlagMaskCommand` on the key events alone leaves Command latched DOWN system-wide —
/// measured during this issue's proof of concept in both `kCGEventSourceStateHIDSystemState` and
/// `CombinedSessionState`, on the founder's own machine, where every click afterwards became a
/// Command-click until a clearing event was posted. Nothing in a normal test run notices, because
/// the damage is to a global the test does not read.
package enum SyntheticCopyChord {

  /// The result of one attempt, as three states rather than a Bool.
  ///
  /// **`clearFailed` is a success that could not tidy up after itself, and it is deliberately not a
  /// failure.** By the time the clearing event can fail, the copy has already been posted and the
  /// word may already be on the board — refusing there would throw away a capture in order to report
  /// a machine state the user cannot act on differently. The caller logs it loudly and keeps the
  /// text. (`modifierReleaseFailed` was proposed as a refusal during review and rejected for exactly
  /// this reason.)
  enum PostResult: Equatable {
    /// Posted, and Command was cleared afterwards.
    ///
    /// **`posted` means WE POSTED, never that the app received or acted on it.** `CGEvent.postToPid`
    /// returns nothing and there is no delivery receipt, so this value is a statement about our own
    /// side of the boundary. It is safe only because the caller does not treat it as the outcome:
    /// `SelectionAcquisition` goes on to judge by the ARTIFACT, polling the pasteboard's change
    /// count, and reports `copyRefused` when the board never moves however cleanly this returned.
    ///
    /// Stated because the opposite is the ordinary mistake — judging an outcome by whether the call
    /// terminated rather than by whether the thing happened — and a case named `posted` reads like
    /// success at every call site that has not read this.
    case posted
    /// Posted, and the clearing event could not be created or sent.
    case clearFailed
    /// Nothing was posted: the event source or the key events could not be created.
    case notPosted
  }

  /// Post Command+C at one process.
  ///
  /// - Parameter pid: the process to aim at. **Never re-derived here** — it comes from the sample
  ///   the Accessibility read used, so the chord cannot land on whatever came forward since.
  /// - Parameter copyKeyCode: the virtual key that means "c" on the ACTIVE layout. See
  ///   `copyKeyCode()`; passing a constant is the defect that resolver exists to prevent.
  ///
  /// **Aimed at the pid rather than the session tap**, so the chord can only reach the application
  /// the read sampled, never whatever came forward since. **The target must be frontmost to
  /// answer:** measured 2026-10-23 (#3986), Chrome, Safari and TextEdit behind Finder copied nothing
  /// from a pid-targeted Cmd+C (WhatsApp answered from the background on 2026-08-26, which is not
  /// the rule). `SelectionAcquisition` step 2a brings the target back first.
  @MainActor
  static func post(at pid: pid_t, copyKeyCode: CGKeyCode) -> PostResult {
    // `.hidSystemState` rather than `.combinedSessionState`: the flags we are about to set and clear
    // are read back from the HID state by the caller's modifier check, and setting one state while
    // reading the other is how a clear looks like it never happened.
    guard let source = CGEventSource(stateID: .hidSystemState),
      let events = PasteService.pasteEvents(
        keyCode: copyKeyCode, modifier: .command, source: source)
    else { return .notPosted }

    postBracketed(events, to: pid)

    // **`clearFailed` is now unreachable from this function and the case stays**, because the state
    // it names is still real: a release we posted can be lost by the window server, and a future
    // path that cannot prebuild its release would need it. Deleting a case to make a switch shorter
    // is how a state stops being handled rather than stops existing.
    return .posted
  }

  /// Post a modifier-framed paste chord (Cmd+V or Ctrl+V) at one process, returning a typed result
  /// that checks user modifiers AFTER event construction and immediately before the first post
  /// (#1070).
  @MainActor
  package static func postPasteResult(
    at pid: pid_t,
    modifier: PasteService.PasteKeyModifier = .command,
    modifiersHeld: () -> Bool = PasteService.userModifiersHeld
  ) -> PasteService.PasteKeystrokeResult {
    switch postPasteFailure(at: pid, modifier: modifier, modifiersHeld: modifiersHeld) {
    case nil: .posted
    case .modifiersHeld: .modifiersHeld
    default: .eventCreationFailed
    }
  }

  /// `postPasteResult` with the typed reason it did not post (#5331): nil when posted,
  /// `keyUnavailable` when the layout has no "v", `creationFailed` when the source or events could
  /// not be made, `modifiersHeld` when a user modifier read held.
  @MainActor
  package static func postPasteFailure(
    at pid: pid_t,
    modifier: PasteService.PasteKeyModifier = .command,
    modifiersHeld: () -> Bool = PasteService.userModifiersHeld
  ) -> PasteCGEventFailureReason? {
    let key: CGKeyCode? =
      switch modifier {
      case .command: keyCode(for: "v")
      case .control: unmodifiedKeyCode(for: "v") ?? keyCode(for: "v")
      }
    guard let key else { return .keyUnavailable }
    guard let source = CGEventSource(stateID: .hidSystemState),
      let events = PasteService.pasteEvents(keyCode: key, modifier: modifier, source: source)
    else { return .creationFailed }
    guard !modifiersHeld() else { return .modifiersHeld }
    postBracketed(events, to: pid)
    return nil
  }

  /// Single pid-targeted bracketed posting site shared by synthetic Copy and Paste chords (#1070).
  /// Modifier is released BEFORE the key hold (#3978 cloud review): until `modifierUp`, the target
  /// app has seen the modifier go down and not come up, so a key the user types into it during the
  /// wait could arrive as a shortcut.
  @MainActor
  private static func postBracketed(_ events: PasteService.PasteChordEvents, to pid: pid_t) {
    let modifierDown = events.modifierDown
    let keyDown = events.keyDown
    let modifierUp = events.modifierUp
    let keyUp = events.keyUp
    modifierDown.postToPid(pid)
    keyDown.postToPid(pid)
    modifierUp.postToPid(pid)
    SyntheticKeyHold.beforeRelease()
    keyUp.postToPid(pid)
  }

  /// Which virtual key means "c" on the keyboard layout that is active RIGHT NOW.
  ///
  /// **Never `kVK_ANSI_C`, and the reason is that a wrong answer here is INVISIBLE.** Virtual key 8
  /// is a physical POSITION on an ANSI board; under Dvorak and several non-US layouts that position
  /// is a different letter. Posting it would press the wrong key, the app would decline to copy, and
  /// the run would report `copyRefused` — which is indistinguishable from an app that genuinely did
  /// not answer. A silent wrong result wearing a known failure's clothes, and the only thing that
  /// catches a regression is the alternate-layout Live UAT case.
  ///
  /// **The ASCII-capable layout, not the current input source.** With a Japanese or Chinese input
  /// method active there is no Latin layout to translate against, and macOS itself resolves keyboard
  /// shortcuts through the ASCII-capable layout — so that is the one that answers the question
  /// "which key does this user press for copy".
  ///
  /// Returns nil rather than a guess when the layout cannot be read; the caller decides what to do
  /// with that, and what it does is documented at the call site rather than hidden here.
  @MainActor
  static func copyKeyCode() -> CGKeyCode? {
    keyCode(for: "c")
  }

  /// Command+V at one process, bracketed by `flagsChanged` events so Command is never left latched
  /// (see `post`). The key is the one that means "v" under Command on the active layout, so a Dvorak
  /// user's panel gets Paste and never another shortcut; an unreadable layout posts nothing (the
  /// creation-failure path). True when posted; posted is not delivered, and the caller's landing
  /// check, or the destination itself, judges the outcome. Shared by the dictation owner path
  /// (#3423) and Paste Last's chord when a launcher panel holds the keyboard (#3437).
  @MainActor
  package static func postCommandV(at pid: pid_t) -> Bool {
    postPasteResult(at: pid, modifier: .command) == .posted
  }

  /// #1070: post Cmd+V or Ctrl+V at one process.
  @MainActor
  package static func postPaste(
    at pid: pid_t, modifier: PasteService.PasteKeyModifier = .command
  ) -> Bool {
    postPasteResult(at: pid, modifier: modifier) == .posted
  }

  /// The key every front-path Command+V presses (#3437): the one that means "v" under Command
  /// on the active layout, so a Dvorak user gets Paste and never Command+K (physical V types "k"
  /// there). When the layout cannot be read, or no key types "v", it falls back to physical V,
  /// which is what every paste pressed before this, so a rare layout read failure never turns a
  /// working paste into a failed one. Read per paste, never cached: a layout switch between two
  /// pastes takes effect on the next one.
  @MainActor
  package static func commandVKeyCode() -> CGKeyCode {
    commandVKeyCode(resolving: { keyCode(for: "v") })
  }

  /// #1070: keycode for Cmd+V (Command layer first) or Ctrl+V (unmodified ASCII "v" layer first,
  /// falling back to Command layer and then physical V).
  @MainActor
  package static func pasteKeyCode(for modifier: PasteService.PasteKeyModifier) -> CGKeyCode {
    switch modifier {
    case .command:
      return commandVKeyCode()
    case .control:
      return commandVKeyCode(resolving: { unmodifiedKeyCode(for: "v") ?? keyCode(for: "v") })
    }
  }

  /// `commandVKeyCode()` with the layout read injected, so a test reaches the fallback without
  /// changing the machine's input source.
  @MainActor
  static func commandVKeyCode(
    resolving resolve: () -> CGKeyCode?,
    logFallback: @escaping @Sendable () -> Void = {
      Task {
        await AppLogger.shared.log(
          "paste_key layout_unreadable: pressing physical V", level: .info,
          category: "PasteService")
      }
    }
  ) -> CGKeyCode {
    if let key = resolve() { return key }
    logFallback()
    return CGKeyCode(kVK_ANSI_V)
  }

  /// Which virtual key means `desired` under Command on the active ASCII-capable layout; the
  /// resolution `copyKeyCode()` documents, for any letter (#3423 uses it for Paste's "v").
  /// Main actor: the TextInputSources calls must run on the main thread in a UI application.
  @MainActor
  static func keyCode(for desired: Character) -> CGKeyCode? {
    guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
      let rawLayout = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
    else { return nil }

    let layoutData = Unmanaged<CFData>.fromOpaque(rawLayout).takeUnretainedValue() as Data
    return keyCode(for: desired, layoutData: layoutData, keyboardType: UInt32(LMGetKbdType()))
  }

  /// Unmodified ASCII-layer lookup for Ctrl+V (#1070): avoids following Command-only remappings
  /// such as Dvorak - QWERTY ⌘ when pressing Control.
  @MainActor
  static func unmodifiedKeyCode(for desired: Character) -> CGKeyCode? {
    guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
      let rawLayout = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
    else { return nil }

    let layoutData = Unmanaged<CFData>.fromOpaque(rawLayout).takeUnretainedValue() as Data
    return unmodifiedKeyCode(
      for: desired, layoutData: layoutData, keyboardType: UInt32(LMGetKbdType()))
  }

  static func unmodifiedKeyCode(
    for desired: Character, layoutData: Data, keyboardType: UInt32
  ) -> CGKeyCode? {
    for candidate in 0..<CGKeyCode(128) {
      guard
        let produced = character(
          forKeyCode: candidate, layoutData: layoutData, keyboardType: keyboardType,
          modifierState: 0)
      else { continue }
      if produced == desired { return candidate }
    }
    return nil
  }

  /// The pure half of `keyCode(for:)`: which key types `desired` under Command (else unmodified)
  /// in the given layout data. No live input-source read, so tests can feed any installed layout.
  static func keyCode(
    for desired: Character, layoutData: Data, keyboardType: UInt32
  ) -> CGKeyCode? {

    // **Resolved under the COMMAND layer, because that is the layer the key will be pressed in.**
    //
    // A layout can map the same physical key to different characters with and without Command, and
    // at least one shipped layout does exactly that on purpose: "Dvorak - QWERTY ⌘" types Dvorak and
    // switches to QWERTY while Command is held, so that Command shortcuts stay where muscle memory
    // left them. Resolving with modifier state 0 finds the key that types an unmodified "c" — the
    // Dvorak position — and `post` then sends that key WITH `.maskCommand`, where the Command layer
    // makes it a different letter entirely. Two different questions, and the wrong one was asked.
    //
    // The failure is invisible: it presents as `copyRefused`, indistinguishable from an app that
    // declined. Found by cloud review on PR #2472, and it is the exact case this function's own doc
    // named as the one most likely to escape.
    //
    // `UCKeyTranslate` wants the modifier flags shifted right by 8, so Command (`cmdKey`, 0x0100)
    // is state 1. Measured on this machine's US layout: both states answer 8, which is what makes
    // this change safe everywhere the two layers agree.
    let commandState = UInt32((cmdKey >> 8) & 0xFF)

    // A REVERSE lookup, because the layout maps key to character and the question is the other way
    // round. 128 translations of one keystroke each, run once per invocation of a user gesture.
    //
    // The unmodified layer is a FALLBACK rather than the answer: a layout whose Command layer
    // produces no plain "c" at all is one we cannot resolve correctly, and a best guess there beats
    // refusing the feature outright — it is the behaviour every layout had before this fix.
    for modifierState in [commandState, UInt32(0)] {
      for candidate in 0..<CGKeyCode(128) {
        guard
          let produced = character(
            forKeyCode: candidate, layoutData: layoutData, keyboardType: keyboardType,
            modifierState: modifierState)
        else { continue }
        if produced == desired { return candidate }
      }
    }
    return nil
  }

  /// The unmodified character one virtual key produces under a given layout.
  ///
  /// `modifierState` is the `UCKeyTranslate` form — the Carbon modifier flags shifted RIGHT by 8 —
  /// not `CGEventFlags`. Passing the wrong one silently answers about a different layer.
  private static func character(
    forKeyCode keyCode: CGKeyCode,
    layoutData: Data,
    keyboardType: UInt32,
    modifierState: UInt32
  ) -> Character? {
    var deadKeyState: UInt32 = 0
    var length = 0
    var characters = [UniChar](repeating: 0, count: 4)

    let status = layoutData.withUnsafeBytes { raw -> OSStatus in
      guard let base = raw.baseAddress else { return OSStatus(paramErr) }
      let layout = base.assumingMemoryBound(to: UCKeyboardLayout.self)
      return UCKeyTranslate(
        layout,
        keyCode,
        UInt16(kUCKeyActionDown),
        modifierState,
        keyboardType,
        OptionBits(kUCKeyTranslateNoDeadKeysBit),
        &deadKeyState,
        characters.count,
        &length,
        &characters)
    }

    guard status == noErr, length == 1, let scalar = UnicodeScalar(characters[0]) else {
      return nil
    }
    return Character(scalar)
  }
}
