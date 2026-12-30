import AppKit
import Testing

@testable import EnviousWisprServices

/// Which of the five shortcuts owns a contested key (#3106).
///
/// When one of these fails, a shortcut steals another's key: pressing Paste Last starts or cancels a
/// recording, a bare modifier fires on the way to a chord, or the app advertises a shortcut that
/// does something else.
///
/// The pair cases are GENERATED from `ShortcutRole.allCases`, not hand-picked, so a sixth role is
/// swept without anyone remembering to add it.
@Suite("Shortcut arbitration across five roles (#3106)", .tags(.productOutcome))
struct ShortcutArbitrationTests {

  private static let rightCommand = ModifierKeyCodes.rightCommand
  private static let allArmed = Set(ShortcutRole.allCases)

  /// Seven distinct chords that share nothing: each needs Control and Option, so no bare modifier is
  /// involved and no two are Carbon-equivalent. Each case overwrites only the roles it is about.
  private static func neutral() -> ShortcutBindings {
    ShortcutBindings(
      record: .keyboard(keyCode: 0, modifiers: [.control, .option]),
      cancel: .keyboard(keyCode: 1, modifiers: [.control, .option]),
      recordUnpolished: .keyboard(keyCode: 6, modifiers: [.control, .option]),
      recordTranslated: .keyboard(keyCode: 7, modifiers: [.control, .option]),
      quickAdd: .keyboard(keyCode: 2, modifiers: [.control, .option]),
      pasteLast: .keyboard(keyCode: 3, modifiers: [.control, .option]),
      copyLast: .keyboard(keyCode: 5, modifiers: [.control, .option]),
      toggleMeeting: .keyboard(keyCode: 11, modifiers: [.control, .option]))
  }

  private static func set(
    _ role: ShortcutRole, _ binding: ShortcutBinding, in b: inout ShortcutBindings
  ) {
    switch role {
    case .record: b.record = binding
    case .cancel: b.cancel = binding
    case .recordUnpolished: b.recordUnpolished = binding
    case .recordTranslated: b.recordTranslated = binding
    case .quickAdd: b.quickAdd = binding
    case .pasteLast: b.pasteLast = binding
    case .copyLast: b.copyLast = binding
    case .toggleMeeting: b.toggleMeeting = binding
    }
  }

  /// Every (higher, lower) pair in severity order.
  private static var orderedPairs: [(higher: ShortcutRole, lower: ShortcutRole)] {
    let roles = ShortcutRole.allCases
    var pairs: [(ShortcutRole, ShortcutRole)] = []
    for i in roles.indices {
      for j in roles.indices where j > i { pairs.append((roles[i], roles[j])) }
    }
    return pairs
  }

  // MARK: Defaults

  @Test(
    "Severity order is Record, Cancel, Unpolished, Translate, Quick Add, Paste Last, Copy Last, Toggle Meeting"
  )
  func severityOrderIsPinned() {
    #expect(
      ShortcutRole.allCases == [
        .record, .cancel, .recordUnpolished, .recordTranslated, .quickAdd, .pasteLast, .copyLast,
        .toggleMeeting,
      ])
    #expect(ShortcutRole.optionalRecordRoles == [.recordUnpolished, .recordTranslated])
    #expect(ShortcutRole.recordTranslated.polishIntent == .translate)
    #expect(ShortcutRole.recordTranslated.defaultBinding == .unbound)
    #expect(ShortcutRole.toggleMeeting.defaultBinding == .unbound)
    #expect(ShortcutRole.toggleMeeting.allowsUnbound)
    #expect(!ShortcutRole.toggleMeeting.isRecordRole)
  }

  @Test("An ineligible Record and translate key holds no Carbon chord and takes no key (#5005)")
  func ineligibleTranslateIsUnarmed() {
    let armed = ShortcutRole.armedRoles(cancelArmed: true, recordTranslatedEligible: true)
    let unarmed = ShortcutRole.armedRoles(cancelArmed: true, recordTranslatedEligible: false)
    #expect(armed.contains(.recordTranslated))
    #expect(!unarmed.contains(.recordTranslated))
    #expect(unarmed.contains(.recordUnpolished), "Unpolished never depends on eligibility")
    #expect(
      !ShortcutRole.armedRoles(cancelArmed: false, recordTranslatedEligible: true)
        .contains(.cancel))

    let bindings = Self.neutral()
    #expect(ShortcutMatcher.mayHoldCarbonChord(.recordTranslated, in: bindings, armed: armed))
    #expect(!ShortcutMatcher.mayHoldCarbonChord(.recordTranslated, in: bindings, armed: unarmed))

    // A saved bare Translate key over a lower chord that needs it: displaces only while armed.
    var saved = Self.neutral()
    saved.recordTranslated = .keyboard(keyCode: Self.rightCommand, modifiers: [])
    saved.quickAdd = .keyboard(keyCode: 9, modifiers: [.command])
    #expect(!ShortcutMatcher.mayHoldCarbonChord(.quickAdd, in: saved, armed: armed))
    #expect(ShortcutMatcher.mayHoldCarbonChord(.quickAdd, in: saved, armed: unarmed))
    #expect(
      ShortcutMatcher.role(
        forBareModifierKeyCode: Self.rightCommand, bindings: saved, armed: unarmed) == nil)
    #expect(
      ShortcutMatcher.displacingRole(
        of: .quickAdd, in: saved.active(recordTranslatedEligible: true)) == .recordTranslated)
    #expect(
      ShortcutMatcher.displacingRole(
        of: .quickAdd, in: saved.active(recordTranslatedEligible: false)) == nil)
    // The saved binding itself is untouched; only the armed view drops it.
    #expect(saved.active(recordTranslatedEligible: false).recordTranslated == .unbound)
    #expect(saved.recordTranslated.isBound)
    #expect(
      saved.active(recordTranslatedEligible: false).recordUnpolished == saved.recordUnpolished)
  }

  @Test("The two optional record keys refuse each other's exact keys in both directions")
  func optionalRecordRolesRefuseDuplicates() {
    let chord = ShortcutBinding.keyboard(keyCode: 3, modifiers: [.command, .option])
    var bindings = Self.neutral()
    bindings.recordUnpolished = chord
    #expect(
      ShortcutMatcher.refusal(assigning: chord, to: .recordTranslated, in: bindings)
        == .sameAs(.recordUnpolished))
    bindings = Self.neutral()
    bindings.recordTranslated = chord
    #expect(
      ShortcutMatcher.refusal(assigning: chord, to: .recordUnpolished, in: bindings)
        == .sameAs(.recordTranslated))
  }

  @Test("Paste Last ships as Control-Command-V and Copy Last as Control-Command-C")
  func shippedDefaults() {
    #expect(
      ShortcutRole.pasteLast.defaultBinding
        == .keyboard(keyCode: 9, modifiers: [.control, .command]))
    #expect(
      ShortcutRole.copyLast.defaultBinding
        == .keyboard(keyCode: 8, modifiers: [.control, .command]))
  }

  @Test("Every bound shipped default owns its own binding; Record without AI Polish starts unbound")
  func shippedDefaultsDoNotContend() {
    #expect(ShortcutRole.recordUnpolished.defaultBinding == .unbound)
    for role in ShortcutRole.allCases {
      #expect(
        ShortcutMatcher.ownsItsBinding(role, in: .shipped) == role.defaultBinding.isBound, "\(role)"
      )
      #expect(ShortcutMatcher.displacingRole(of: role, in: .shipped) == nil, "\(role)")
      // Only a chord can hold a Carbon registration; Record ships as a bare modifier.
      #expect(
        ShortcutMatcher.mayHoldCarbonChord(role, in: .shipped, armed: Self.allArmed)
          == ShortcutBindings.shipped[role].isCarbonRegistrable, "\(role)")
    }
    #expect(!ShortcutMatcher.mayHoldCarbonChord(.record, in: .shipped, armed: Self.allArmed))
    #expect(
      !ShortcutMatcher.mayHoldCarbonChord(.recordUnpolished, in: .shipped, armed: Self.allArmed))
    #expect(ShortcutMatcher.mayHoldCarbonChord(.pasteLast, in: .shipped, armed: Self.allArmed))
  }

  // MARK: The same binding on two roles

  @Test(
    "A chord two roles share belongs to the more severe one",
    arguments: ShortcutArbitrationTests.orderedPairs.map { [$0.higher, $0.lower] })
  func sharedChordGoesToTheHigherRole(_ pair: [ShortcutRole]) {
    let (higher, lower) = (pair[0], pair[1])
    var bindings = Self.neutral()
    let shared = ShortcutBinding.keyboard(keyCode: 9, modifiers: [.control, .command])
    Self.set(higher, shared, in: &bindings)
    Self.set(lower, shared, in: &bindings)

    #expect(ShortcutMatcher.ownsItsBinding(higher, in: bindings))
    #expect(!ShortcutMatcher.ownsItsBinding(lower, in: bindings))
    #expect(!ShortcutMatcher.mayHoldCarbonChord(lower, in: bindings, armed: Self.allArmed))
    #expect(ShortcutMatcher.mayHoldCarbonChord(higher, in: bindings, armed: Self.allArmed))

    // Cancel is armed only during a recording; the rest of the time the chord is the lower role's.
    if higher == .cancel {
      let idle = Self.allArmed.subtracting([.cancel])
      #expect(ShortcutMatcher.mayHoldCarbonChord(lower, in: bindings, armed: idle))
    }
  }

  @Test(
    "A bare modifier two roles share goes to the more severe armed one",
    arguments: ShortcutArbitrationTests.orderedPairs.map { [$0.higher, $0.lower] })
  func sharedBareModifierGoesToTheHigherRole(_ pair: [ShortcutRole]) {
    let (higher, lower) = (pair[0], pair[1])
    var bindings = Self.neutral()
    let bare = ShortcutBinding.keyboard(keyCode: Self.rightCommand, modifiers: [])
    Self.set(higher, bare, in: &bindings)
    Self.set(lower, bare, in: &bindings)

    #expect(
      ShortcutMatcher.role(
        forBareModifierKeyCode: Self.rightCommand, bindings: bindings, armed: Self.allArmed)
        == higher)
    if higher == .cancel {
      let idle = Self.allArmed.subtracting([.cancel])
      #expect(
        ShortcutMatcher.role(
          forBareModifierKeyCode: Self.rightCommand, bindings: bindings, armed: idle)
          == lower)
    }
  }

  // MARK: Prefix collisions, both directions

  @Test(
    "A higher bare modifier takes a lower chord that needs it: not advertised",
    arguments: ShortcutArbitrationTests.orderedPairs.map { [$0.higher, $0.lower] })
  func higherBareModifierInterceptsLowerChord(_ pair: [ShortcutRole]) {
    let (higher, lower) = (pair[0], pair[1])
    var bindings = Self.neutral()
    Self.set(higher, .keyboard(keyCode: Self.rightCommand, modifiers: []), in: &bindings)
    Self.set(lower, .keyboard(keyCode: 9, modifiers: [.command]), in: &bindings)
    #expect(!ShortcutMatcher.ownsItsBinding(lower, in: bindings))
    // Registration is given up too, or one press fires the bare role AND the chord. Accepted cost:
    // the chord no longer works with the OTHER side's Command key either.
    #expect(!ShortcutMatcher.mayHoldCarbonChord(lower, in: bindings, armed: Self.allArmed))
    if higher == .cancel {
      let idle = Self.allArmed.subtracting([.cancel])
      #expect(ShortcutMatcher.mayHoldCarbonChord(lower, in: bindings, armed: idle))
    }

    // Paired: a chord that does not need Command is untouched.
    Self.set(lower, .keyboard(keyCode: 9, modifiers: [.control]), in: &bindings)
    #expect(ShortcutMatcher.ownsItsBinding(lower, in: bindings))
    #expect(ShortcutMatcher.mayHoldCarbonChord(lower, in: bindings, armed: Self.allArmed))
  }

  @Test(
    "A lower bare modifier a higher armed chord needs is refused",
    arguments: ShortcutArbitrationTests.orderedPairs.map { [$0.higher, $0.lower] })
  func lowerBareModifierYieldsToHigherChord(_ pair: [ShortcutRole]) {
    let (higher, lower) = (pair[0], pair[1])
    var bindings = Self.neutral()
    Self.set(higher, .keyboard(keyCode: 9, modifiers: [.command]), in: &bindings)
    Self.set(lower, .keyboard(keyCode: Self.rightCommand, modifiers: []), in: &bindings)

    #expect(
      ShortcutMatcher.role(
        forBareModifierKeyCode: Self.rightCommand, bindings: bindings, armed: Self.allArmed)
        == nil)
    #expect(!ShortcutMatcher.ownsItsBinding(lower, in: bindings))
    if higher == .cancel {
      // Disarmed Cancel reserves nothing: the bare key is the lower role's between recordings.
      let idle = Self.allArmed.subtracting([.cancel])
      #expect(
        ShortcutMatcher.role(
          forBareModifierKeyCode: Self.rightCommand, bindings: bindings, armed: idle)
          == lower)
    }
  }

  // MARK: Globe

  @Test("Globe counts as a prefix in both directions; Carbon ignores Fn")
  func globe() {
    let globe = ShortcutBinding.keyboard(keyCode: ModifierKeyCodes.globe, modifiers: [])
    let fnChord = ShortcutBinding.keyboard(keyCode: 9, modifiers: [.function, .control])

    // A higher bare Globe intercepts a lower Fn chord.
    var bindings = Self.neutral()
    bindings.record = globe
    bindings.pasteLast = fnChord
    #expect(!ShortcutMatcher.ownsItsBinding(.pasteLast, in: bindings))
    #expect(!ShortcutMatcher.mayHoldCarbonChord(.pasteLast, in: bindings, armed: Self.allArmed))

    // A lower bare Globe yields to a higher Fn chord.
    bindings = Self.neutral()
    bindings.quickAdd = fnChord
    bindings.copyLast = globe
    #expect(
      ShortcutMatcher.role(
        forBareModifierKeyCode: ModifierKeyCodes.globe, bindings: bindings, armed: Self.allArmed)
        == nil)

    // To Carbon, the same chord with and without Fn is one chord.
    #expect(
      ShortcutMatcher.carbonEquivalent(fnChord, .keyboard(keyCode: 9, modifiers: [.control])))
  }

  // MARK: Capture-time refusal

  @Test("A standard Mac shortcut is refused for every role, Caps Lock or not")
  func systemShortcutsRefused() {
    for role in ShortcutRole.allCases {
      #expect(
        ShortcutMatcher.refusal(
          assigning: .keyboard(keyCode: 9, modifiers: [.command]), to: role, in: .shipped)
          == .systemShortcut, "\(role): Command-V")
      #expect(
        ShortcutMatcher.refusal(
          assigning: .keyboard(keyCode: 8, modifiers: [.command, .capsLock]), to: role,
          in: .shipped) == .systemShortcut, "\(role): Command-C with Caps Lock")
    }
    // The File menu and Find, which every document app answers (second-pass review, #3106).
    for (key, name) in [
      (1, "S Save"), (45, "N New"), (31, "O Open"), (35, "P Print"),
      (3, "F Find"), (43, ", Settings"),
    ] as [(UInt16, String)] {
      #expect(
        ShortcutMatcher.refusal(
          assigning: .keyboard(keyCode: key, modifiers: [.command]), to: .quickAdd, in: .shipped)
          == .systemShortcut, "Command-\(name)")
    }
    // Paired: the shipped Control-Command chords are not system shortcuts.
    #expect(
      ShortcutMatcher.refusal(
        assigning: ShortcutRole.pasteLast.defaultBinding, to: .pasteLast, in: .shipped) == nil)
  }

  @Test(
    "Duplicates are refused both ways; a prefix clash only against a more severe role",
    arguments: ShortcutArbitrationTests.orderedPairs.map { [$0.higher, $0.lower] })
  func captureRefusesOnlyUpward(_ pair: [ShortcutRole]) {
    let (higher, lower) = (pair[0], pair[1])
    let chord = ShortcutBinding.keyboard(keyCode: 9, modifiers: [.command, .option])
    var bindings = Self.neutral()
    Self.set(higher, chord, in: &bindings)
    #expect(ShortcutMatcher.refusal(assigning: chord, to: lower, in: bindings) == .sameAs(higher))

    // An exact duplicate is refused in BOTH directions (founder, 2026-09-22: "already in use").
    bindings = Self.neutral()
    Self.set(lower, chord, in: &bindings)
    #expect(ShortcutMatcher.refusal(assigning: chord, to: higher, in: bindings) == .sameAs(lower))

    // A PREFIX clash with a lower role is allowed (the higher role wins and the lower row says so),
    // EXCEPT assigning bare Cancel over an optional record role's chord, which is refused in both
    // orders so an optional recording chord cannot be silently broken while recording.
    bindings = Self.neutral()
    Self.set(lower, .keyboard(keyCode: 3, modifiers: [.command, .option]), in: &bindings)
    let expectedUpward: ShortcutRefusal? =
      (higher == .cancel && ShortcutRole.optionalRecordRoles.contains(lower))
      ? .modifierConflict(lower) : nil
    #expect(
      ShortcutMatcher.refusal(
        assigning: .keyboard(keyCode: Self.rightCommand, modifiers: []), to: higher, in: bindings)
        == expectedUpward)

    // Prefix, both directions, against the higher role. Command-Option-F, not Command-V or
    // Command-F: those are standard Mac shortcuts and would be refused for that reason first.
    bindings = Self.neutral()
    Self.set(higher, .keyboard(keyCode: Self.rightCommand, modifiers: []), in: &bindings)
    #expect(
      ShortcutMatcher.refusal(
        assigning: .keyboard(keyCode: 3, modifiers: [.command, .option]), to: lower, in: bindings)
        == .modifierConflict(higher))
    bindings = Self.neutral()
    Self.set(higher, .keyboard(keyCode: 3, modifiers: [.command, .option]), in: &bindings)
    #expect(
      ShortcutMatcher.refusal(
        assigning: .keyboard(keyCode: Self.rightCommand, modifiers: []), to: lower, in: bindings)
        == .modifierConflict(higher))
  }

  @Test("Record may move to bare Right Command even though Paste Last's default needs Command")
  func recordIsNeverVetoedByALimb() {
    #expect(
      ShortcutMatcher.refusal(
        assigning: .keyboard(keyCode: Self.rightCommand, modifiers: []), to: .record, in: .shipped)
        == nil)
    var moved = ShortcutBindings.shipped
    moved.record = .keyboard(keyCode: Self.rightCommand, modifiers: [])
    #expect(!ShortcutMatcher.ownsItsBinding(.pasteLast, in: moved), "Paste Last yields and says so")
  }

  @Test("The row's 'taken by' answer agrees with ownership for every probe")
  func displacingRoleAgreesWithOwnership() {
    let probes: [ShortcutBinding] = [
      .keyboard(keyCode: Self.rightCommand, modifiers: []),
      .keyboard(keyCode: 9, modifiers: [.command]),
      .keyboard(keyCode: 9, modifiers: [.control, .command]),
      .keyboard(keyCode: ModifierKeyCodes.globe, modifiers: []),
      .keyboard(keyCode: 9, modifiers: [.function, .control]),
    ]
    for (higher, lower) in Self.orderedPairs {
      for a in probes {
        for b in probes {
          var bindings = Self.neutral()
          Self.set(higher, a, in: &bindings)
          Self.set(lower, b, in: &bindings)
          for role in [higher, lower] {
            #expect(
              ShortcutMatcher.ownsItsBinding(role, in: bindings)
                == (ShortcutMatcher.displacingRole(of: role, in: bindings) == nil),
              "\(role) with \(higher)=\(a), \(lower)=\(b)")
          }
        }
      }
    }
    var moved = ShortcutBindings.shipped
    moved.record = .keyboard(keyCode: Self.rightCommand, modifiers: [])
    #expect(ShortcutMatcher.displacingRole(of: .pasteLast, in: moved) == .record)
  }

  @Test("Unbound never owns, displaces, or collides; required roles refuse clear; ANSI A is bound")
  func unboundAndRequiredRoles() {
    #expect(ShortcutBinding.unbound.isBound == false)
    let ansiA = ShortcutBinding.keyboard(keyCode: 0, modifiers: [])
    #expect(ansiA.isBound && ansiA != .unbound)

    for role in ShortcutRole.allCases {
      let expected: ShortcutRefusal? = role.allowsUnbound ? nil : .requiredShortcut
      #expect(ShortcutMatcher.refusal(assigning: .unbound, to: role, in: .shipped) == expected)
    }

    // Conflicting saved data (bare Cancel + Command-Option-F optional record): Cancel still wins.
    var saved = Self.neutral()
    saved.cancel = .keyboard(keyCode: Self.rightCommand, modifiers: [])
    saved.recordUnpolished = .keyboard(keyCode: 3, modifiers: [.command, .option])
    #expect(ShortcutMatcher.ownsItsBinding(.cancel, in: saved))
    #expect(!ShortcutMatcher.ownsItsBinding(.recordUnpolished, in: saved))
    #expect(ShortcutMatcher.displacingRole(of: .recordUnpolished, in: saved) == .cancel)

    // Unbound never displaces lower roles.
    saved.recordUnpolished = .unbound
    #expect(!ShortcutMatcher.ownsItsBinding(.recordUnpolished, in: saved))
    #expect(ShortcutMatcher.displacingRole(of: .quickAdd, in: saved) == nil)
  }

  // MARK: Lower roles never decide a higher role's answer

  @Test("Changing a lower role's binding never changes a higher role's ownership")
  func lowerRolesCannotTakeFromHigher() {
    let probes: [ShortcutBinding] = [
      .keyboard(keyCode: Self.rightCommand, modifiers: []),
      .keyboard(keyCode: 9, modifiers: [.command]),
      .keyboard(keyCode: 0, modifiers: [.control, .option]),
    ]
    for (higher, lower) in Self.orderedPairs {
      for higherBinding in probes {
        for lowerBinding in probes {
          var bindings = Self.neutral()
          Self.set(higher, higherBinding, in: &bindings)
          let before = ShortcutMatcher.ownsItsBinding(higher, in: bindings)
          Self.set(lower, lowerBinding, in: &bindings)
          #expect(
            ShortcutMatcher.ownsItsBinding(higher, in: bindings) == before,
            "\(lower) changed \(higher)'s answer")
        }
      }
    }
  }

  // MARK: Sticky Keys dedicated record family (#5060)

  @Test("Sticky Keys Toggle tap dedicates both sides of Option or Control to Record symmetrically")
  func stickyKeysDedicatedRecordFamilyArbitration() {
    let pairs: [(UInt16, UInt16)] = [
      (ModifierKeyCodes.rightOption, ModifierKeyCodes.leftOption),
      (ModifierKeyCodes.leftControl, ModifierKeyCodes.rightControl),
    ]
    for kc in [
      ModifierKeyCodes.leftOption, ModifierKeyCodes.rightOption,
      ModifierKeyCodes.leftControl, ModifierKeyCodes.rightControl,
    ] {
      #expect(StickyKeysModifierPolicy.isSupportedBareModifier(keyCode: kc, modifiers: []))
      #expect(!StickyKeysModifierPolicy.isSupportedBareModifier(keyCode: kc, modifiers: [.shift]))
    }
    for kc in [
      ModifierKeyCodes.leftCommand, ModifierKeyCodes.rightCommand,
      ModifierKeyCodes.leftShift, ModifierKeyCodes.rightShift, ModifierKeyCodes.globe,
    ] {
      #expect(!StickyKeysModifierPolicy.isSupportedBareModifier(keyCode: kc, modifiers: []))
    }
    #expect(!StickyKeysModifierPolicy.isSupportedBareModifier(.unbound))

    // Base bindings whose chords use [.command, .shift] so bare Option/Control collide with no
    // neutral chord.
    func base() -> ShortcutBindings {
      ShortcutBindings(
        record: .keyboard(keyCode: 0, modifiers: [.command, .shift]),
        cancel: .keyboard(keyCode: 53, modifiers: []),
        recordUnpolished: .unbound,
        recordTranslated: .unbound,
        quickAdd: .keyboard(keyCode: 2, modifiers: [.command, .shift]),
        pasteLast: .keyboard(keyCode: 11, modifiers: [.command, .shift]),
        copyLast: .keyboard(keyCode: 5, modifiers: [.command, .shift]))
    }

    for (recordKey, oppositeKey) in pairs {
      let recordBare = ShortcutBinding.keyboard(keyCode: recordKey, modifiers: [])
      let oppositeBare = ShortcutBinding.keyboard(keyCode: oppositeKey, modifiers: [])

      var sticky = base()
      sticky.record = recordBare
      sticky.quickAdd = oppositeBare
      sticky.stickyRecordTapEnabled = true
      #expect(sticky.active(recordTranslatedEligible: false).stickyRecordTapEnabled)
      #expect(
        ShortcutMatcher.role(
          forBareModifierKeyCode: oppositeKey, bindings: sticky, armed: Self.allArmed) == .record)
      #expect(!ShortcutMatcher.ownsItsBinding(.quickAdd, in: sticky))
      #expect(ShortcutMatcher.displacingRole(of: .quickAdd, in: sticky) == .record)
      var withoutQuickAdd = base()
      withoutQuickAdd.record = recordBare
      withoutQuickAdd.stickyRecordTapEnabled = true
      #expect(
        ShortcutMatcher.refusal(assigning: oppositeBare, to: .pasteLast, in: withoutQuickAdd)
          == .sameAs(.record))

      // Reverse save direction: proposing bare Record when another role holds the opposite side.
      var reverse = base()
      reverse.quickAdd = oppositeBare
      reverse.stickyRecordTapEnabled = true
      #expect(
        ShortcutMatcher.refusal(assigning: recordBare, to: .record, in: reverse)
          == .sameAs(.quickAdd))

      // Off by default: opposite physical sides stay independent.
      sticky.stickyRecordTapEnabled = false
      withoutQuickAdd.stickyRecordTapEnabled = false
      #expect(
        ShortcutMatcher.role(
          forBareModifierKeyCode: oppositeKey, bindings: sticky, armed: Self.allArmed) == .quickAdd)
      #expect(ShortcutMatcher.ownsItsBinding(.quickAdd, in: sticky))
      #expect(ShortcutMatcher.displacingRole(of: .quickAdd, in: sticky) == nil)
      #expect(
        ShortcutMatcher.refusal(assigning: oppositeBare, to: .pasteLast, in: withoutQuickAdd) == nil
      )
      #expect(
        ShortcutMatcher.refusal(
          assigning: recordBare, to: .record, in: reverse.settingSticky(false)) == nil)
    }

    // Command is ineligible for Sticky Keys tap, so opposite Command sides never merge.
    var cmd = base()
    cmd.record = .keyboard(keyCode: ModifierKeyCodes.rightCommand, modifiers: [])
    cmd.quickAdd = .keyboard(keyCode: ModifierKeyCodes.leftCommand, modifiers: [])
    cmd.stickyRecordTapEnabled = true
    #expect(cmd.activeStickyRecordFamily == nil)
    // Neutral chords above use .command, so clear them to F-keys to test pure Left vs Right Command.
    cmd.pasteLast = .keyboard(keyCode: 96, modifiers: [])
    cmd.copyLast = .keyboard(keyCode: 97, modifiers: [])
    #expect(ShortcutMatcher.ownsItsBinding(.quickAdd, in: cmd))
    #expect(ShortcutMatcher.displacingRole(of: .quickAdd, in: cmd) == nil)
  }
}

extension ShortcutBindings {
  fileprivate func settingSticky(_ enabled: Bool) -> ShortcutBindings {
    var copy = self
    copy.stickyRecordTapEnabled = enabled
    return copy
  }
}
