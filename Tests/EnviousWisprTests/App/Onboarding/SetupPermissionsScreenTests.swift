import AVFoundation
import AppKit
import EnviousWisprCore
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices

/// #4528 D4b (plan M81): Setup's Permissions screen.
///
/// **Product Outcome.** When this fails, a person on the Permissions screen sees the wrong card
/// for their microphone or Accessibility state, presses a button that asks macOS again when it
/// can no longer answer (so nothing happens), sees an app button labelled "Allow" that
/// competes with the macOS alert's own Allow (#4590), or cannot tell that a waiting row's button
/// reopens System Settings.
@MainActor
@Suite(.tags(.productOutcome))
struct SetupPermissionsScreenTests {
  typealias P = SetupPermissions

  @Test("the live microphone status maps to not asked, allowed or turned off")
  func microphoneMapping() {
    #expect(P.Microphone(.notDetermined) == .notAsked)
    #expect(P.Microphone(.authorized) == .allowed)
    #expect(P.Microphone(.denied) == .turnedOff)
    #expect(
      P.Microphone(.restricted) == .turnedOff, "a managed Mac must get Settings, not a dead Allow")
  }

  @Test("each state shows the mockup's cards and copy, Accessibility second")
  func cardsPerState() {
    #expect(P.microphoneRow(.notAsked) == .ask)
    #expect(P.microphoneRow(.turnedOff) == .fix)
    #expect(P.microphoneRow(.allowed) == .allowed)
    #expect(P.accessibilityRow(microphone: .notAsked, accessibilityAllowed: false) == .later)
    #expect(P.accessibilityRow(microphone: .turnedOff, accessibilityAllowed: false) == .later)
    #expect(P.accessibilityRow(microphone: .allowed, accessibilityAllowed: false) == .ask)
    #expect(P.accessibilityRow(microphone: .notAsked, accessibilityAllowed: true) == .allowed)
    #expect(P.title(.notAsked, accessibilityAllowed: false) == "Two quick permissions")
    #expect(P.title(.turnedOff, accessibilityAllowed: false) == "One switch to flip")
    #expect(P.title(.allowed, accessibilityAllowed: false) == "Two quick permissions")
    #expect(P.title(.allowed, accessibilityAllowed: true) == "Permissions are set")
    #expect(P.subtitle(.allowed, accessibilityAllowed: true) == "Next, choose your dictation key.")
    #expect(
      P.subtitle(.notAsked, accessibilityAllowed: false)
        == "macOS asks before any app can listen or type.\nYou stay in control of both.")
    #expect(
      P.note(.allowed, accessibilityAllowed: false, waiting: false)
        == "Setup continues once both permissions are on.")
    #expect(
      P.note(.allowed, accessibilityAllowed: true, waiting: false)
        == "Taking you to your dictation key…")
    #expect(
      P.note(.turnedOff, accessibilityAllowed: false, waiting: true)
        == "Waiting for the switch in System Settings…")
  }

  @Test("the Accessibility breadcrumb follows the macOS version")
  func accessibilitySettingsPane() {
    #expect(
      P.accessibilitySettingsPane(version: .init(majorVersion: 26, minorVersion: 6, patchVersion: 2))
        == "Privacy & Security › Accessibility")
    #expect(
      P.accessibilitySettingsPane(version: .init(majorVersion: 27, minorVersion: 0, patchVersion: 0))
        == "Privacy & Security › Device Control and Data Access")
    #expect(
      P.accessibilitySettingsPane(version: .init(majorVersion: 27, minorVersion: 2, patchVersion: 0))
        == "Privacy & Security › Device Control and Data Access")
    #expect(
      P.accessibilitySettingsPane(version: .init(majorVersion: 27, minorVersion: 3, patchVersion: 0))
        == "Privacy & Security")
  }

  /// #5544: the Settings row names the pane where EnviousWispr is listed; Setup keeps its own.
  @Test("the Settings Accessibility row names the pane for the macOS version")
  func settingsRowAccessibilityPane() {
    #expect(
      P.settingsRowAccessibilityPane(version: .init(majorVersion: 26, minorVersion: 6, patchVersion: 2))
        == "Privacy & Security › Accessibility")
    #expect(
      P.settingsRowAccessibilityPane(version: .init(majorVersion: 27, minorVersion: 2, patchVersion: 0))
        == "Privacy & Security › Device Control and Data Access")
    #expect(
      P.settingsRowAccessibilityPane(version: .init(majorVersion: 27, minorVersion: 3, patchVersion: 0))
        == "Privacy & Security › System & App Protection Override")
  }

  /// #4590: the small accent buttons (permission rows, recovery cards) keep readable text when
  /// hovered. `firstRunButtonHover` measured 4.07:1 under `firstRunOnAccent` in dark mode.
  @Test("small button text clears 4.5:1 at rest and hovered, in both appearances")
  func smallButtonContrast() throws {
    for appearance in [NSAppearance.Name.aqua, .darkAqua] {
      let text = try #require(PreviewPillPalette.resolved(.firstRunOnAccent, in: appearance))
      for (name, fill) in [("rest", Color.obAccent), ("hover", Color.firstRunSmallButtonHover)] {
        let background = try #require(PreviewPillPalette.resolved(fill, in: appearance))
        let ratio = Self.contrast(text, background)
        #expect(
          ratio >= 4.5,
          "\(name) in \(appearance.rawValue): \(String(format: "%.2f", ratio)):1 is below 4.5:1")
      }
    }
    // Control: the measure catches the defect this token replaced (dark primary hover, 4.07:1).
    let darkText = try #require(PreviewPillPalette.resolved(.firstRunOnAccent, in: .darkAqua))
    let oldHover = try #require(PreviewPillPalette.resolved(.firstRunButtonHover, in: .darkAqua))
    #expect(Self.contrast(darkText, oldHover) < 4.5)
  }

  private static func contrast(_ a: NSColor, _ b: NSColor) -> CGFloat {
    func luminance(_ c: NSColor) -> CGFloat {
      func channel(_ v: CGFloat) -> CGFloat {
        v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
      }
      return 0.2126 * channel(c.redComponent) + 0.7152 * channel(c.greenComponent)
        + 0.0722 * channel(c.blueComponent)
    }
    let (l1, l2) = (luminance(a), luminance(b))
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
  }

  @Test("Continue only asks a never-asked microphone; every other press opens Settings and waits")
  func buttonsAndWaiting() {
    #expect(P.buttonTitle(row: .microphone, microphone: .notAsked, waiting: false) == "Continue")
    #expect(
      P.buttonAccessibilityName(row: .microphone, microphone: .notAsked, waiting: false)
        == "Continue to microphone access")
    #expect(
      P.buttonTitle(row: .microphone, microphone: .turnedOff, waiting: false) == "Open Settings")
    #expect(
      P.buttonTitle(row: .accessibility, microphone: .allowed, waiting: false) == "Open Settings")
    #expect(
      P.buttonTitle(row: .accessibility, microphone: .allowed, waiting: true) == "Open again")
    #expect(
      P.buttonAccessibilityName(row: .accessibility, microphone: .allowed, waiting: true)
        == "Open System Settings again")

    var waiting = P.Waiting()
    // The macOS prompt answers a never-asked microphone with a new state: no wait.
    let again1 = waiting.press(.microphone, microphone: .notAsked)
    #expect(again1 == false)
    #expect(waiting.isEmpty)
    // Turned off: Open Settings waits; a second press is a repeat that reopens Settings.
    let again2 = waiting.press(.microphone, microphone: .turnedOff)
    #expect(again2 == false)
    #expect(waiting.contains(.microphone))
    let again3 = waiting.press(.microphone, microphone: .turnedOff)
    #expect(again3)
    waiting.sync(microphone: .allowed, accessibilityAllowed: false)
    #expect(waiting.isEmpty, "the microphone kept waiting after it was allowed")
    // Accessibility: the first press asks macOS, the next reopens the pane, until it is on.
    let again4 = waiting.press(.accessibility, microphone: .allowed)
    #expect(again4 == false)
    let again5 = waiting.press(.accessibility, microphone: .allowed)
    #expect(again5)
    waiting.sync(microphone: .allowed, accessibilityAllowed: false)
    #expect(waiting.contains(.accessibility), "waiting ended before the switch was flipped")
    waiting.sync(microphone: .allowed, accessibilityAllowed: true)
    #expect(waiting.isEmpty)
  }

  @MainActor
  final class Calls {
    var requests = 0
    var prompts = 0
    var opened: [String] = []
  }

  private static func service(
    _ calls: Calls, microphone: AVAuthorizationStatus, accessibility: Bool = false
  ) -> PermissionsService {
    PermissionsService(
      accessibilityReader: { accessibility }, microphoneReader: { microphone },
      microphoneRequester: {
        await MainActor.run { calls.requests += 1 }
        return false
      },
      openMicrophoneSettings: { calls.opened.append($0.absoluteString) },
      accessibilityPrompter: {
        MainActor.assumeIsolated { calls.prompts += 1 }
        return false
      },
      calendarReader: { .notAsked },
      flagStore: TestDefaults.permissionFlags())
  }

  @Test("the screen's actions reach the real owners: prompt, Microphone pane, Accessibility pane")
  func liveActions() async {
    let asked = Calls()
    await SetupPermissionsActions.live(Self.service(asked, microphone: .notDetermined))
      .microphone()
    #expect(asked.requests == 1 && asked.opened.isEmpty)

    let denied = Calls()
    let actions = SetupPermissionsActions.live(Self.service(denied, microphone: .denied))
    await actions.microphone()
    #expect(denied.requests == 0)
    #expect(
      denied.opened == [
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
      ])

    actions.accessibility(false)
    #expect(denied.prompts == 1, "the first Accessibility press must ask macOS")
    if #available(macOS 27.3, *) {
      #expect(denied.opened.count == 2, "The first click must open Settings even if no alert appears")
      #expect(denied.opened.last?.hasSuffix("?Privacy_Accessibility") == true)
    } else {
      #expect(denied.opened.count == 1, "Earlier macOS versions present the alert first")
    }
    actions.accessibility(true)
    #expect(denied.prompts == 1, "a repeat press asked macOS again instead of opening the pane")
    #expect(
      denied.opened.last
        == "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
  }

  @Test("Choose Apps shows the repair row and footer; pending reads as Checking, never Allowed")
  func chooseAppsInputs() {
    // When this fails, a Choose Apps user sees Allowed (or the ordinary request card that cannot
    // fix it), or a grant still waiting for its posting answer is shown as done.
    #expect(P.accessibilityInputs(.classified(.full)) == (true, true, false))
    #expect(P.accessibilityInputs(.classified(.limited)) == (false, true, true))
    #expect(P.accessibilityInputs(.classified(.pending)) == (false, false, false))
    #expect(P.accessibilityInputs(.classified(.denied)) == (false, true, false))
    #expect(P.accessibilityInputs(.classified(nil)) == (false, false, false))
    #expect(P.accessibilityInputs(.raw(true)) == (true, true, false), "no posting check: as before")
    #expect(P.accessibilityInputs(.raw(nil)) == (false, false, false))
    #expect(P.accessibilityRow(microphone: .notAsked, accessibilityAllowed: false, accessibilityLimited: true) == .limited)
    #expect(
      P.accessibilityRow(
        microphone: .allowed, accessibilityAllowed: false, accessibilityResolved: false,
        accessibilityLimited: false) == .later)
    #expect(
      P.note(.allowed, accessibilityAllowed: false, waiting: true, accessibilityLimited: true)
        == "Setup goes on by itself once it's fixed.")
    #expect(
      P.note(.allowed, accessibilityAllowed: false, waiting: false, accessibilityResolved: false)
        == "Checking permissions…")
    #expect(!P.bothAllowed(.allowed, false), "Choose Apps never lets Return continue")
  }

  @Test("the repair box's Open Settings opens the Accessibility pane and never asks macOS")
  func repairOpensSettingsOnly() {
    // When this fails, Open Settings shows the macOS alert, which cannot switch Choose Apps to
    // Override, instead of the pane where the four steps happen.
    let calls = Calls()
    let actions = SetupPermissionsActions.live(Self.service(calls, microphone: .authorized))
    actions.openAccessibilitySettings()
    #expect(calls.prompts == 0)
    #expect(
      calls.opened == ["x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"])
  }

  @Test("Setup uses the Add menu from macOS 27.3 and keeps the microphone switch")
  func addMenu() {
    #expect(P.usesAddMenu(version: .init(majorVersion: 27, minorVersion: 2, patchVersion: 1)) == false)
    #expect(P.usesAddMenu(version: .init(majorVersion: 27, minorVersion: 3, patchVersion: 0)))
    #expect(P.usesAddMenu(version: .init(majorVersion: 28, minorVersion: 0, patchVersion: 0)))
    if #available(macOS 27.3, *) {
      #expect(P.note(.allowed, accessibilityAllowed: false, waiting: true)
        == "Waiting for approval in System Settings…")
    }
    let calls = Calls()
    _ = Self.service(calls, microphone: .authorized).requestAccessibilityAccess()
    #expect(calls.prompts == 1 && calls.opened.isEmpty, "Only Setup opts into opening the pane")
  }

  @Test("The guide fits beside Settings or stays in Setup without covering the approvals")
  func placement() throws {
    let air = CGRect(x: 0, y: 0, width: 1470, height: 835)
    let centered = CGRect(x: 365, y: 0, width: 740, height: 835)
    let right = try #require(SetupAccessibilityPanel.placement(settings: centered, displays: [air]))
    #expect(right == CGRect(x: 1117, y: 95.5, width: 341, height: 644))
    let shifted = centered.offsetBy(dx: 240, dy: 0)
    let left = try #require(SetupAccessibilityPanel.placement(settings: shifted, displays: [air]))
    #expect(left.maxX == shifted.minX - 12 && left.width == 396)

    let narrow = CGRect(x: 0, y: 0, width: 1280, height: 710)
    #expect(SetupAccessibilityPanel.placement(
      settings: centered.offsetBy(dx: -95, dy: 0), displays: [narrow]) == nil)
    let external = CGRect(x: -1920, y: -100, width: 1920, height: 1050)
    let onExternal = centered.offsetBy(dx: -1920, dy: 0)
    let second = try #require(SetupAccessibilityPanel.placement(
      settings: onExternal, displays: [air, external]))
    #expect(external.contains(second) && second.minX > onExternal.maxX)
  }

  @Test("A wider Applications picker keeps Add clear until the guide can return")
  func pickerPlacement() throws {
    let display = CGRect(x: 0, y: 86, width: 1512, height: 863)
    let settings = CGRect(x: 280, y: 86, width: 740, height: 863)
    let picker = CGRect(x: 304, y: 397, width: 904, height: 448)
    let normal = try #require(SetupAccessibilityPanel.placement(settings: settings, displays: [display]))
    #expect(normal.contains(CGPoint(x: 1148, y: 429)), "The old placement would cover Add")
    func window(_ rect: CGRect, _ layer: Int, pid: pid_t = 42) -> [String: Any] {
      [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer,
       kCGWindowBounds as String: rect.dictionaryRepresentation]
    }
    for layer in [0, 8] {  // Measured picker when Settings is inactive and active.
      let windows = [window(picker, layer), window(settings, 0), window(display, 0, pid: 43)]
      let target = try #require(SetupAccessibilityPanel.Footprint(pid: 42, windows: windows))
      #expect(target.pane == settings && target.occupied == settings.union(picker))
      #expect(SetupAccessibilityPanel.placement(settings: target.occupied, displays: [display]) == nil)
      let wide = CGRect(x: 0, y: 0, width: 1920, height: 1080)
      let beside = try #require(SetupAccessibilityPanel.placement(settings: target.occupied, displays: [wide]))
      #expect(beside.minX == picker.maxX + 12)
    }
  }

  @Test("Moving help into Setup preserves the active step until dismissal")
  func guideHandoff() {
    let guide = SetupAccessibilityPanel()
    guide.selection.wrappedValue = .confirm
    guide.showInline()
    #expect(guide.inline && guide.selection.wrappedValue == .confirm)
    guide.dismiss()
    #expect(guide.inline == false && guide.selection.wrappedValue == .add)
  }

  // MARK: - Render (evidence for visual review, in this checkout's ignored build folder)

  struct Shot {
    let name: String
    let microphone: P.Microphone
    let accessibility: Bool
    var waiting: Set<P.Permission> = []
    /// #4923: allowed with Choose Apps; `refused` adds the manual restart line.
    var limited = false
    var refused = false
    /// #5647: the app is about to restart itself.
    var restarting = false
  }

  static let shots: [Shot] = [
    Shot(name: "microphone-ask", microphone: .notAsked, accessibility: false),
    Shot(name: "microphone-turned-off", microphone: .turnedOff, accessibility: false),
    Shot(
      name: "microphone-waiting", microphone: .turnedOff, accessibility: false,
      waiting: [.microphone]),
    Shot(name: "accessibility-ask", microphone: .allowed, accessibility: false),
    Shot(
      name: "accessibility-waiting", microphone: .allowed, accessibility: false,
      waiting: [.accessibility]),
    Shot(name: "all-set", microphone: .allowed, accessibility: true),
    Shot(
      name: "accessibility-limited", microphone: .allowed, accessibility: false,
      waiting: [.accessibility], limited: true),
    Shot(
      name: "accessibility-limited-refused", microphone: .allowed, accessibility: false,
      limited: true, refused: true),
    Shot(
      name: "accessibility-restarting", microphone: .allowed, accessibility: false,
      limited: true, restarting: true),
  ]

  @Test("every state renders at rest in light and dark")
  func renders() throws {
    _ = NSApplication.shared
    let folder = RepoRoot.url.appending(path: "build/design-render")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    var seen: Set<Data> = []
    // Every capture is the resting screen. Under Reduce Motion the entrance rise and check pop
    // are already at rest, so no capture waits out the 0.4 s animation (that wait was 8 s here).
    for shot in Self.shots {
      let still = try Self.png(shot, dark: false, reduceMotion: true)
      let dark = try Self.png(shot, dark: true, reduceMotion: true)
      #expect(still != dark, "\(shot.name): dark mode painted the same as light")
      try still.write(to: folder.appending(path: "setup-permissions-\(shot.name)-light.png"))
      try dark.write(to: folder.appending(path: "setup-permissions-\(shot.name)-dark.png"))
      try still.write(
        to: folder.appending(path: "setup-permissions-\(shot.name)-reduce-motion.png"))
      seen.insert(still)
    }
    #expect(seen.count == Self.shots.count, "two states painted the same screen")
  }

  private static func png(_ shot: Shot, dark: Bool, reduceMotion: Bool) throws -> Data {
    let screen = SetupPermissionsScreen(
      microphone: shot.microphone, accessibilityAllowed: shot.accessibility,
      accessibilityLimited: shot.limited, limitedRelaunchRefused: shot.refused,
      limitedRestartPending: shot.restarting, dictationKey: "Right Option",
      actions: SetupPermissionsActions(microphone: {}, accessibility: { _ in }),
      onContinue: {}, onBack: {}, waiting: P.Waiting(shot.waiting)
    )
    .padding(.horizontal, SetupLayout.contentPadding)
    .padding(.bottom, SetupLayout.contentPadding)
    .frame(width: SetupLayout.windowWidth, height: SetupLayout.contentHeight)
    .background(Color.obCardBg)
    .environment(\.overlayReduceMotionOverride, reduceMotion)
    let size = CGSize(width: SetupLayout.windowWidth, height: SetupLayout.contentHeight)
    let host = NSHostingView(rootView: screen)
    host.frame = NSRect(origin: .zero, size: size)
    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = host.appearance
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    // The entrance rise and check pop (0.4 s, DesignMotion.firstRunRise) start on appear; let
    // them finish so the picture shows the resting screen. Under Reduce Motion they are already
    // at rest. This wait is why the render test takes a few seconds (12 moving captures).
    RunLoop.main.run(until: Date().addingTimeInterval(reduceMotion ? 0.05 : 0.5))
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    return try #require(rep.representation(using: .png, properties: [:]))
  }
}
