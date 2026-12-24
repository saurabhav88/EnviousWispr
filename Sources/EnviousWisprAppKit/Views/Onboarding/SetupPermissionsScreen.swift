import SwiftUI

/// Setup's Permissions screen (#4528 D4b, plan M81; mockup `isPermissions`, copy verbatim).
///
/// Plain inputs only: the two live permission states, the injected actions, the dictation key's
/// name and `onContinue`/`onBack`. It reads and sends no flow event and writes no setting; the
/// router hooks it to the `.permissions` step, and the flow's own auto-advance moves on once both
/// permissions are on. Reduce Motion comes from `overlayReduceMotionOverride`, like its siblings.
struct SetupPermissionsScreen: View {
  let microphone: SetupPermissions.Microphone
  let accessibilityAllowed: Bool
  let accessibilityResolved: Bool
  /// #4923: allowed with Choose Apps; the row shows the repair box instead of a request control.
  /// #5625: also true while that repair is under way and access reads off or pending.
  let accessibilityLimited: Bool
  /// #4923: the limited repair restart was refused; the box adds the quit-and-reopen line.
  let limitedRelaunchRefused: Bool
  /// #5647: the app is about to restart itself; the box says only that.
  let limitedRestartPending: Bool
  /// The dictation key's name for the Accessibility card ("such as Right Option").
  let dictationKey: String
  let accessibilityPanel: SetupAccessibilityPanel?
  let actions: SetupPermissionsActions
  let onContinue: () -> Void
  let onBack: () -> Void

  /// Rows waiting for the switch in System Settings after Open Settings (view-local; cleared once
  /// that permission is on).
  @State private var waiting: SetupPermissions.Waiting

  /// `waiting` seeds the view-local waiting rows (render checks); a live screen starts with none.
  init(
    microphone: SetupPermissions.Microphone, accessibilityAllowed: Bool,
    accessibilityResolved: Bool = true, accessibilityLimited: Bool = false,
    limitedRelaunchRefused: Bool = false, limitedRestartPending: Bool = false,
    dictationKey: String,
    accessibilityPanel: SetupAccessibilityPanel? = nil,
    actions: SetupPermissionsActions, onContinue: @escaping () -> Void,
    onBack: @escaping () -> Void, waiting: SetupPermissions.Waiting = .init()
  ) {
    self.microphone = microphone
    self.accessibilityAllowed = accessibilityAllowed
    self.accessibilityResolved = accessibilityResolved
    self.accessibilityLimited = accessibilityLimited
    self.limitedRelaunchRefused = limitedRelaunchRefused
    self.limitedRestartPending = limitedRestartPending
    self.dictationKey = dictationKey
    self.accessibilityPanel = accessibilityPanel
    self.actions = actions
    self.onContinue = onContinue
    self.onBack = onBack
    var seeded = waiting
    // #4923: a limited grant ends the wait too; the repair box takes over that row.
    seeded.sync(
      microphone: microphone, accessibilityAllowed: accessibilityAllowed || accessibilityLimited)
    _waiting = State(initialValue: seeded)
  }

  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  @Environment(\.overlayReduceMotionOverride) private var reduceMotionOverride
  private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

  private var both: Bool {
    SetupPermissions.bothAllowed(
      microphone, accessibilityAllowed, accessibilityResolved: accessibilityResolved)
  }
  private var isWaiting: Bool { waiting.isEmpty == false }

  var body: some View {
    Group {
      if let accessibilityPanel, accessibilityPanel.inline {
        SetupAccessibilityGuide(
          dictationKey: dictationKey, hide: accessibilityPanel.dismiss,
          step: accessibilityPanel.selection
        )
        .onExitCommand(perform: accessibilityPanel.dismiss)
      } else {
        permissionCards
      }
    }
    .onChange(of: accessibilityAllowed || accessibilityLimited || microphone != .allowed) {
      _, end in
      if end { accessibilityPanel?.dismiss() }
    }
    .onChange(of: microphone) { old, new in
      if new == .allowed, old != .allowed { granted() }
    }
    .onChange(of: accessibilityAllowed || accessibilityLimited) { _, end in
      if end { granted() }
    }
  }

  /// #5625: the repair box can make this page taller than Setup's window (German), which cut Back
  /// and the step strip. The first layout that fits wins: the whole page, then the page without
  /// the decorative logo, and a scroll only when neither fits.
  private var permissionCards: some View {
    ViewThatFits(in: .vertical) {
      permissionPage(showsLogo: true)
      permissionPage(showsLogo: false)
      ScrollView { permissionPage(showsLogo: false) }
        .scrollBounceBehavior(.basedOnSize)
    }
  }

  private func permissionPage(showsLogo: Bool) -> some View {
    VStack(spacing: 0) {
      if showsLogo {
        SetupLipsView(state: .calm)
          .padding(.bottom, DesignSpacing.lg)
      }
      Text(
        SetupPermissions.title(
          microphone, accessibilityAllowed: accessibilityAllowed,
          accessibilityResolved: accessibilityResolved)
      )
      .font(.firstRunDisplay)
      .fixedSize(horizontal: false, vertical: true)  // a long German title wraps, never truncates
      .multilineTextAlignment(.center)
      .foregroundStyle(Color.obTextPrimary)
      .accessibilityAddTraits(.isHeader)
      Text(
        SetupPermissions.subtitle(
          microphone, accessibilityAllowed: accessibilityAllowed,
          accessibilityResolved: accessibilityResolved)
      )
      .font(.firstRunBody)
      .fixedSize(horizontal: false, vertical: true)
      .multilineTextAlignment(.center)
      .foregroundStyle(Color.obTextSecondary)
      .padding(.top, DesignSpacing.md)
      .padding(.bottom, DesignSpacing.xxxl - DesignSpacing.xs)
      VStack(spacing: DesignSpacing.md) {
        microphoneRow
        accessibilityRow
      }
      Spacer(minLength: 0)
      footer
      // Visible way back (D6, orchestrator D4b r0): a mouse-only person on a Mac whose
      // microphone is restricted by management cannot turn it on and must not be stuck here.
      // Escape triggers the same link.
      SetupLinkButton(title: "Back", quiet: true, action: onBack)
        .keyboardShortcut(.cancelAction)
        .padding(.top, DesignSpacing.xs)
    }
    .padding(.top, DesignSpacing.xs)
  }

  private func granted() {
    waiting.sync(
      microphone: microphone, accessibilityAllowed: accessibilityAllowed || accessibilityLimited)
  }

  // MARK: - Rows

  @ViewBuilder private var microphoneRow: some View {
    switch SetupPermissions.microphoneRow(microphone) {
    case .checking:
      HStack(spacing: DesignSpacing.xl) {
        SetupPermissionTile(symbol: "mic.fill", allowed: false)
        rowText(title: "Microphone", detail: "Checking microphone access…")
        Text("Checking…")
          .textCase(.uppercase)
          .font(.firstRunEyebrow)
          .tracking(0.8)
          .foregroundStyle(Color.firstRunTextTertiary)
          .fixedSize()
      }
      .padding(.vertical, DesignSpacing.xl)
      .padding(.horizontal, DesignSpacing.xxl)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous).fill(
          .sunlitCard(.obSurface))
      )
      .accessibilityElement(children: .combine)
    case .allowed:
      SetupPermissionAllowedRow(
        symbol: "mic.fill", title: "Microphone", detail: "Allowed. Your audio stays on this Mac.",
        reduceMotion: reduceMotion)
    case .ask:
      SetupCard {
        VStack(alignment: .leading, spacing: DesignSpacing.xl) {
          header(
            .microphone, symbol: "mic.fill", title: "Microphone",
            detail: "So EnviousWispr can hear you.")
          Text("macOS will ask you once. Choose Allow.")
            .font(.firstRunBody)
            .foregroundStyle(Color.obTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
          HStack(spacing: DesignSpacing.md) {
            Image(systemName: "lock.fill")
              .font(.firstRunCaption)
              .foregroundStyle(Color.firstRunSuccessText)
              .accessibilityHidden(true)
            Text("Your audio never leaves this Mac.")
              .font(.firstRunCaption)
              .foregroundStyle(Color.obTextSecondary)
          }
        }
      }
    case .fix:
      SetupCard {
        VStack(alignment: .leading, spacing: DesignSpacing.xl) {
          header(
            .microphone, symbol: "mic.fill", title: "Turn the microphone on",
            detail: "macOS has it switched off for EnviousWispr. One switch fixes it.")
          SetupSettingsPreview(pane: "Privacy & Security › Microphone", reduceMotion: reduceMotion)
          Text(
            "Flip this switch on. EnviousWispr notices by itself. If it still shows off, quit and reopen EnviousWispr."
          )
          .font(.firstRunCaption)
          .foregroundStyle(Color.obTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  @ViewBuilder private var accessibilityRow: some View {
    switch SetupPermissions.accessibilityRow(
      microphone: microphone, accessibilityAllowed: accessibilityAllowed,
      accessibilityResolved: accessibilityResolved, accessibilityLimited: accessibilityLimited)
    {
    case .limited:
      VStack(spacing: DesignSpacing.md) {
        HStack(spacing: DesignSpacing.xl) {
          SetupPermissionTile(symbol: "accessibility", allowed: false)
          rowText(title: "Accessibility", detail: "Needs one quick fix.")
        }
        .padding(.vertical, DesignSpacing.xl)
        .padding(.horizontal, DesignSpacing.xxl)
        .background(
          RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous).fill(
            .sunlitCard(.obSurface))
        )
        .accessibilityElement(children: .combine)
        ChooseAppsRepairBox(
          host: .setup, restartRefused: limitedRelaunchRefused,
          restartPending: limitedRestartPending
        ) {
          SetupPermissionButton(
            title: "Open Settings", accessibilityName: "Open System Settings", waiting: false
          ) { actions.openAccessibilitySettings() }
        }
      }
      .modifier(SetupRise(delay: 0, reduceMotion: reduceMotion, duration: 0.3))
    case .allowed:
      SetupPermissionAllowedRow(
        symbol: "accessibility", title: "Accessibility",
        detail: "Allowed. Your words can land in any app.", reduceMotion: reduceMotion)
    case .later:
      HStack(spacing: DesignSpacing.xl) {
        SetupPermissionTile(symbol: "accessibility", allowed: false)
        rowText(title: "Accessibility", detail: "So your words land in any app.")
        Text("Step 2 of 2")
          .textCase(.uppercase)
          .font(.firstRunEyebrow)
          .tracking(0.8)
          .foregroundStyle(Color.firstRunTextTertiary)
          .fixedSize()
      }
      .padding(.vertical, DesignSpacing.xl)
      .padding(.horizontal, DesignSpacing.xxl)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous).fill(
          .sunlitCard(.obSurface))
      )
      .accessibilityElement(children: .combine)
    case .ask:
      SetupCard {
        VStack(alignment: .leading, spacing: DesignSpacing.xl) {
          header(
            .accessibility, symbol: "accessibility", title: "Accessibility",
            detail: "So your words land in any app.")
          if SetupPermissions.usesAddMenu() {
            Text("Click **+** below the list to add EnviousWispr. We’ll show you how.")
              .font(.firstRunBody)
              .foregroundStyle(Color.obTextSecondary)
              .fixedSize(horizontal: false, vertical: true)
            if waiting.contains(.accessibility), let accessibilityPanel {
              SetupLinkButton(title: "Show guide", action: accessibilityPanel.showInline)
            }
          } else {
            SetupSettingsPreview(
              pane: SetupPermissions.accessibilitySettingsPane(), reduceMotion: reduceMotion)
          }
          VStack(alignment: .leading, spacing: DesignSpacing.xs) {
            reason("It hears your dictation key, such as \(dictationKey).")
            reason("It pastes your words into the app you are using.")
            reason("It lays out emails and spells file names as your screen shows them.")
            reason("It stays on your Mac. Nothing you type is sent to us.")
          }
        }
      }
      .modifier(SetupRise(delay: 0, reduceMotion: reduceMotion, duration: 0.3))
    }
  }

  private func header(
    _ row: SetupPermissions.Permission, symbol: String, title: LocalizedStringKey,
    detail: LocalizedStringKey
  ) -> some View {
    HStack(spacing: DesignSpacing.xl) {
      SetupPermissionTile(symbol: symbol, allowed: false)
      rowText(title: title, detail: detail)
      SetupPermissionButton(
        title: SetupPermissions.buttonTitle(
          row: row, microphone: microphone, waiting: waiting.contains(row)),
        accessibilityName: SetupPermissions.buttonAccessibilityName(
          row: row, microphone: microphone, waiting: waiting.contains(row)),
        waiting: waiting.contains(row)
      ) { press(row) }
    }
  }

  private func rowText(title: LocalizedStringKey, detail: LocalizedStringKey) -> some View {
    VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
      Text(title).font(.firstRunLabel).foregroundStyle(Color.obTextPrimary)
      Text(detail).font(.firstRunCaption).foregroundStyle(Color.obTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  private func reason(_ text: LocalizedStringKey) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: DesignSpacing.md) {
      Image(systemName: "checkmark")
        .font(.firstRunCaption.weight(.heavy))
        .foregroundStyle(Color.firstRunSuccessText)
        .accessibilityHidden(true)
      Text(text)
        .font(.firstRunCaption)
        .foregroundStyle(Color.obTextSecondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  /// One press of a row's button. The first Accessibility press asks macOS; a press while waiting
  /// reopens System Settings, so missing the switch never strands the person.
  private func press(_ row: SetupPermissions.Permission) {
    let again = waiting.press(row, microphone: microphone)
    switch row {
    case .microphone: Task { await actions.microphone() }
    case .accessibility:
      actions.accessibility(again)
      if SetupPermissions.usesAddMenu() { accessibilityPanel?.show(dictationKey: dictationKey) }
    }
  }

  // MARK: - Footer

  private var footer: some View {
    HStack(spacing: DesignSpacing.sm) {
      Text(
        SetupPermissions.note(
          microphone, accessibilityAllowed: accessibilityAllowed, waiting: isWaiting,
          accessibilityResolved: accessibilityResolved, accessibilityLimited: accessibilityLimited)
      )
      .font(.firstRunCaption)
      .foregroundStyle(Color.obTextSecondary)
    }
    .frame(height: SetupMetrics.linksHeight)
    .padding(.top, DesignSpacing.xl)
    .background {
      // The mockup shows no Continue control here: Return continues once both are on (the flow
      // refuses it before). Kept out of sight and out of the pointer's way; Back is the visible
      // link below.
      Group {
        Button("Continue", action: onContinue)
          .keyboardShortcut(.defaultAction)
          .disabled(!both)
      }
      .opacity(0)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
    }
  }
}

// MARK: - Parts

/// The row icon well (mockup `tile`; `ok` tone once allowed).
private struct SetupPermissionTile: View {
  let symbol: String
  let allowed: Bool

  var body: some View {
    Image(systemName: symbol)
      .font(.firstRunLabel)
      .foregroundStyle(allowed ? Color.obSuccess : Color.obAccent)
      .frame(width: SetupMetrics.tileSize, height: SetupMetrics.tileSize)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous)
          .fill(allowed ? Color.obSuccessSoft : Color.firstRunAccentSoft)
      )
      .accessibilityHidden(true)
  }
}

/// An allowed permission (mockup `row` with an `ok` tile and a popped check).
private struct SetupPermissionAllowedRow: View {
  let symbol: String
  let title: LocalizedStringKey
  let detail: LocalizedStringKey
  let reduceMotion: Bool
  @State private var popped = false

  var body: some View {
    HStack(spacing: DesignSpacing.xl) {
      SetupPermissionTile(symbol: symbol, allowed: true)
      VStack(alignment: .leading, spacing: DesignSpacing.xxs) {
        Text(title).font(.firstRunLabel).foregroundStyle(Color.obTextPrimary)
        Text(detail).font(.firstRunCaption).foregroundStyle(Color.obTextSecondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
      Image(systemName: "checkmark.circle.fill")
        .font(.firstRunTitle)
        .symbolRenderingMode(.palette)
        .foregroundStyle(Color.white, Color.obSuccess)
        .scaleEffect(popped || reduceMotion ? 1 : 0.6)
        .opacity(popped || reduceMotion ? 1 : 0)
        .accessibilityHidden(true)
    }
    .padding(.vertical, DesignSpacing.xl)
    .padding(.horizontal, DesignSpacing.xxl)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous).fill(
        .sunlitCard(.obSurface))
    )
    .accessibilityElement(children: .combine)
    .onAppear {
      // Shown either way, so turning Reduce Motion off later never hides the check.
      if reduceMotion {
        popped = true
      } else {
        withAnimation(DesignMotion.firstRunRise) { popped = true }
      }
    }
  }
}

/// The in-card button (mockup `btn-sm`, 36 high): accent fill, a spinner while waiting.
private struct SetupPermissionButton: View {
  let title: LocalizedStringKey
  let accessibilityName: LocalizedStringKey
  let waiting: Bool
  let action: () -> Void
  @State private var hovering = false
  @Environment(\.overlayReduceMotionOverride) private var reduceMotionOverride
  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion

  var body: some View {
    Button(action: action) {
      HStack(spacing: DesignSpacing.sm) {
        if waiting {
          SetupSpinner(reduceMotion: reduceMotionOverride ?? systemReduceMotion, onAccent: true)
        }
        Text(title).font(.firstRunLabel)
      }
      .foregroundStyle(Color.firstRunOnAccent)
      .padding(.horizontal, DesignSpacing.xxl)
      .frame(height: SetupMetrics.tileSize)
      .background(
        RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous)
          .fill(hovering ? Color.firstRunSmallButtonHover : Color.obAccent)
      )
      .contentShape(RoundedRectangle(cornerRadius: DesignRadius.md, style: .continuous))
    }
    .buttonStyle(.plain)
    .fixedSize()
    .onHover { hovering = $0 }
    .animation(
      (reduceMotionOverride ?? systemReduceMotion) ? nil : SettingsHover.animation, value: hovering
    )
    .accessibilityLabel(Text(accessibilityName))
  }
}

/// The System Settings preview (mockup `mock`): the pane's path, the app row and its switch,
/// which flips on and back every 3.2 s to show what to do; still (off) under Reduce Motion.
struct SetupSettingsPreview: View {
  let pane: LocalizedStringKey
  let reduceMotion: Bool

  var body: some View {
    VStack(alignment: .leading, spacing: DesignSpacing.md) {
      Text(pane)
        .textCase(.uppercase)
        .font(.firstRunEyebrow)
        .tracking(0.8)
        .foregroundStyle(Color.obTextPrimary)
        .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: DesignSpacing.lg) {
        // Mockup: the tiny app icon in the Settings picture holds still.
        RainbowLipsIcon(size: DesignSpacing.xxxl)
          .accessibilityHidden(true)
        Text(verbatim: "EnviousWispr")
          .font(.firstRunLabel)
          .foregroundStyle(Color.obTextPrimary)
          .frame(maxWidth: .infinity, alignment: .leading)
        TimelineView(.animation(paused: reduceMotion)) { timeline in
          SetupDemoSwitch(
            on: reduceMotion ? 0 : Self.switchPosition(at: timeline.date),
            ring: reduceMotion ? 0 : Self.ringStrength(at: timeline.date))
        }
      }
    }
    .padding(.vertical, DesignSpacing.lg)
    .padding(.horizontal, DesignSpacing.xl)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous).fill(
        .sunlitCard(.obCardBg))
    )
    .overlay(
      RoundedRectangle(cornerRadius: DesignRadius.xl, style: .continuous)
        .strokeBorder(Color.firstRunRule)
        .allowsHitTesting(false)
    )
    .accessibilityHidden(true)
  }

  /// The mockup's `obKnob`/`obTrack` keyframes over 3.2 s: off to 25 %, sliding on to 45 %, on to
  /// 85 %, back off by 100 %. 0 is off, 1 is on.
  static func switchPosition(at date: Date) -> Double {
    let p = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 3.2) / 3.2
    // The mockup's --ease-out, cubic-bezier(.22,1,.36,1).
    func easeOut(_ x: Double) -> Double { FilmEase.soft(x) }
    switch p {
    case ..<0.25: return 0
    case ..<0.45: return easeOut((p - 0.25) / 0.2)
    case ..<0.85: return 1
    default: return 1 - easeOut((p - 0.85) / 0.15)
    }
  }

  /// The mockup's `obRing` beside the knob loop: a focus ring growing to 4 points and back
  /// every 1.6 s (ease-in-out). 0 is no ring, 1 the full ring.
  static func ringStrength(at date: Date) -> Double {
    SetupMotion.pulse(at: date.timeIntervalSinceReferenceDate)
  }
}

/// A macOS-style switch drawn at a position between off (0) and on (1), with the focus ring
/// that draws the eye to it.
private struct SetupDemoSwitch: View {
  let on: Double
  var ring: Double = 0

  var body: some View {
    ZStack(alignment: .leading) {
      Capsule().fill(Color.firstRunButtonDisabled)
      Capsule().fill(Color.obSuccess).opacity(on)
      Circle()
        .fill(Color.white)
        .frame(width: DesignSpacing.xxl, height: DesignSpacing.xxl)
        .padding(DesignSpacing.xxs)
        .offset(x: on * DesignSpacing.xxl)
    }
    .frame(
      width: DesignSpacing.xxl * 2 + DesignSpacing.xs, height: DesignSpacing.xxl + DesignSpacing.xs
    )
    .overlay(
      Capsule()
        .stroke(
          Color(nsColor: .keyboardFocusIndicatorColor).opacity(0.35 * ring), lineWidth: 4 * ring
        )
        .padding(-2 * ring)
    )
  }
}
