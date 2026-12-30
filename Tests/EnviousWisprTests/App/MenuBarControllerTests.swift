@preconcurrency import AVFoundation
import AppKit
import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprASR
@testable import EnviousWisprAppKit
@testable import EnviousWisprAudio
@testable import EnviousWisprPipeline
@testable import EnviousWisprStorage
import EnviousWisprAppKitTestSupport

/// PR-B.3 of #763 — unit tests for `MenuBarController`.
///
/// The identity-preservation gate. `renderMenu(into:state:)` and
/// `iconState(_:)` are pure functions over a `MenuBarViewState`, so the menu
/// surface is golden-tested deterministically against fixtures without posing
/// the concrete `final` homes. Action dispatch is exercised through the real
/// `@objc` selector wired into each rendered menu item.
@MainActor
@Suite("MenuBarController", .tags(.productOutcome))
struct MenuBarControllerTests {

  /// Populates the `NSApp` global before any SUT line touches it
  /// (swift-patterns.md — `NSApp`-touching coordinator test rule).
  init() { _ = NSApplication.shared }

  // MARK: - iconState (pure mapping)

  @Test("iconState: idle + no warning + onboarding complete → idle")
  func iconStateIdle() {
    #expect(MenuBarController.iconState(fixture(pipelineState: .idle)) == .idle)
  }

  @Test("iconState: recording → recording")
  func iconStateRecording() {
    #expect(MenuBarController.iconState(fixture(pipelineState: .recording)) == .recording)
  }

  @Test("iconState: transcribing / polishing / loadingModel → processing")
  func iconStateProcessing() {
    #expect(MenuBarController.iconState(fixture(pipelineState: .transcribing)) == .processing)
    #expect(MenuBarController.iconState(fixture(pipelineState: .polishing)) == .processing)
    #expect(MenuBarController.iconState(fixture(pipelineState: .loadingModel)) == .processing)
  }

  @Test("iconState: error → error")
  func iconStateError() {
    #expect(MenuBarController.iconState(fixture(pipelineState: .error(.modelWedged))) == .error)
  }

  @Test("iconState: complete → idle (no special icon)")
  func iconStateComplete() {
    #expect(MenuBarController.iconState(fixture(pipelineState: .complete)) == .idle)
  }

  @Test("iconState: idle + accessibility warning → error")
  func iconStateAccessibilityWarning() {
    let s = fixture(pipelineState: .idle, showAccessibilityWarning: true)
    #expect(MenuBarController.iconState(s) == .error)
  }

  @Test("iconState: accessibility warning ignored while recording")
  func iconStateWarningIgnoredWhileRecording() {
    // #3883: warnings apply only while the pipeline rests (`!isActive`);
    // an active state such as recording wins.
    let s = fixture(pipelineState: .recording, showAccessibilityWarning: true)
    #expect(MenuBarController.iconState(s) == .recording)
  }

  @Test(
    "iconState: a warning or unfinished Setup shows red in every resting state, not only idle",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/3883", "menu bar warning only when idle"))
  func iconStateWarningInRestingStates() {
    // A finished dictation rests in `.complete` until the next session starts.
    let completeMic = fixture(pipelineState: .complete, showMicrophoneWarning: true)
    #expect(MenuBarController.iconState(completeMic) == .error)
    let advisoryAX = fixture(
      pipelineState: .advisory(.zeroSignal), showAccessibilityWarning: true)
    #expect(MenuBarController.iconState(advisoryAX) == .error)
    let completeSetup = fixture(pipelineState: .complete, onboardingComplete: false)
    #expect(MenuBarController.iconState(completeSetup) == .error)
    // Same-input control: with no warning, a finished take keeps the plain icon.
    #expect(MenuBarController.iconState(fixture(pipelineState: .complete)) == .idle)
    #expect(MenuBarController.iconState(fixture(pipelineState: .advisory(.zeroSignal))) == .idle)
  }

  @Test("iconState: idle + microphone warning → error")
  func iconStateMicrophoneWarning() {
    // #2549
    let s = fixture(pipelineState: .idle, showMicrophoneWarning: true)
    #expect(MenuBarController.iconState(s) == .error)
  }

  @Test("iconState: microphone warning ignored while recording")
  func iconStateMicrophoneWarningIgnoredWhileRecording() {
    // #2549 — mirrors iconStateWarningIgnoredWhileRecording for Accessibility.
    let s = fixture(pipelineState: .recording, showMicrophoneWarning: true)
    #expect(MenuBarController.iconState(s) == .recording)
  }

  @Test("iconState: idle + onboarding incomplete → error")
  func iconStateOnboardingIncomplete() {
    let s = fixture(pipelineState: .idle, onboardingComplete: false)
    #expect(MenuBarController.iconState(s) == .error)
  }

  // MARK: - iconState update cue (#1019)

  @Test("iconState: idle + update available → updatePending")
  func iconStateUpdatePending() {
    let s = fixture(pipelineState: .idle, updateAvailable: true)
    #expect(MenuBarController.iconState(s) == .updatePending)
  }

  @Test(
    "iconState: with the update alert switched off, a waiting update keeps the plain icon (#3441)")
  func iconStateUpdateAlertOff() {
    var s = fixture(pipelineState: .idle, updateAvailable: true)
    s.showUpdateAlert = false
    #expect(MenuBarController.iconState(s) == .idle)
    // The switch only hides the cue; other states are unchanged.
    var recording = fixture(pipelineState: .recording, updateAvailable: true)
    recording.showUpdateAlert = false
    #expect(MenuBarController.iconState(recording) == .recording)
  }

  @Test("renderMenu: the update item stays when the menu bar alert is off (#3441)")
  func renderMenuUpdateItemWithAlertOff() {
    let controller = makeController()
    let menu = NSMenu()
    var state = fixture(
      pipelineState: .idle, updateAvailable: true, updateDisplayVersion: "2.1.4",
      installEnabled: true)
    state.showUpdateAlert = false
    controller.renderMenu(into: menu, state: state)
    #expect(item(menu, id: MenuBarItemID.installUpdate)?.title == "Update ready: Install v2.1.4")
  }

  /// #5047: between Setup Required and Update ready; the polish slot tick leaves it intact.
  @Test("renderMenu: a persistent overlay card's choices sit at the top and answer that card")
  func renderMenuOverlayCardSection() {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let menu = NSMenu()
    let id = PresentationID(rawValue: UUID())
    var state = fixture(
      pipelineState: .idle, onboardingComplete: false, updateAvailable: true, installEnabled: true,
      polishSetupWarning: Self.openAIKeyMissing)
    state.overlayCard = OverlayCardMenu(
      presentation: id, title: "Card title",
      choices: [
        .init(title: "First", action: .finishPolishSetup),
        .init(title: "Second", action: .dismissPolishSetup),
      ])
    spy.polishSetupWarning = Self.openAIKeyMissing
    controller.renderMenu(into: menu, state: state)

    let setup = menu.items.firstIndex { $0.identifier == MenuBarItemID.continueSetup }
    let header = menu.items.firstIndex { $0.title == "Card title" }
    let update = menu.items.firstIndex { $0.identifier == MenuBarItemID.installUpdate }
    #expect(setup.map { $0 + 2 } == header, "the card section is not right after Setup Required")
    #expect(header.map { menu.items[$0].isSectionHeader } == true)
    let choices = menu.items.filter { $0.identifier == MenuBarItemID.overlayCardChoice }
    #expect(choices.map(\.title) == ["First", "Second"])
    #expect(header.map { $0 + 4 } == update, "Update ready does not follow the card's separator")

    perform(choices.last)
    #expect(spy.fired == ["overlayCard:\(id.rawValue.uuidString):dismissPolishSetup"])

    var ready = fixture(pipelineState: .idle, polishSetupWarning: Self.openAIKeyMissing)
    ready.overlayCard = state.overlayCard
    controller.renderMenu(into: menu, state: ready)
    #expect(menu.items.contains { $0.identifier == MenuBarItemID.polishSetup })
    spy.polishSetupWarning = nil
    controller.refreshPolishSlot(in: menu)
    #expect(menu.items.contains { $0.identifier == MenuBarItemID.polishSetup } == false)
    #expect(
      menu.items.filter { $0.identifier == MenuBarItemID.overlayCardChoice }.map(\.title)
        == ["First", "Second"], "the polish tick disturbed the card section")
  }

  @Test("the recording menu offers one exact recovery and retires only its own item")
  func recoveryDiscardCarriesItsAttempt() async throws {
    let lease = EngineLease()
    guard case .granted(let token) = lease.admit(.crashRecovery) else {
      Issue.record("Expected the first recovery to have the engine")
      return
    }
    let offer = RecoveryDiscardOffer(token: token)
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let menu = NSMenu()
    var state = fixture(pipelineState: .idle)
    controller.renderMenu(into: menu, state: state)
    #expect(menu.items.contains { $0.identifier == MenuBarItemID.recoveryDiscard } == false)
    state.recoveryDiscard = offer
    controller.renderMenu(into: menu, state: state)
    let item = try #require(menu.items.first { $0.identifier == MenuBarItemID.recoveryDiscard })
    #expect(item.title == "Discard recovering recording")
    #expect(item.keyEquivalent.isEmpty && item.keyEquivalentModifierMask.isEmpty)
    let index = menu.index(of: item)
    #expect(menu.items[index + 1].isSeparatorItem)
    let record = try #require(menu.items.first { $0.identifier == MenuBarItemID.record })
    #expect(menu.index(of: record) < index)
    try #require(record.action != item.action)
    let toggled = BoundedWait.Signal()
    spy.onToggleRecording = { toggled.fire() }
    perform(record)
    try await BoundedWait.until(toggled)
    #expect(spy.fired == ["toggleRecording"] && spy.recoveryDiscards.isEmpty)
    perform(item)
    #expect(spy.recoveryDiscards == [offer])
    #expect(lease.release(token))
    guard case .granted(let other) = lease.admit(.crashRecovery) else {
      Issue.record("Expected a new recovery admission")
      return
    }
    controller.removeRecoveryDiscard(RecoveryDiscardOffer(token: other), from: menu)
    #expect(menu.items.contains(item))
    controller.removeRecoveryDiscard(offer, from: menu)
    #expect(menu.items.contains(item) == false)
  }

  @Test("iconState: update cue never overrides recording")
  func iconStateUpdateIgnoredWhileRecording() {
    let s = fixture(pipelineState: .recording, updateAvailable: true)
    #expect(MenuBarController.iconState(s) == .recording)
  }

  @Test("iconState: update cue never overrides processing")
  func iconStateUpdateIgnoredWhileProcessing() {
    let s = fixture(pipelineState: .transcribing, updateAvailable: true)
    #expect(MenuBarController.iconState(s) == .processing)
  }

  @Test("iconState: update cue never overrides accessibility warning")
  func iconStateUpdateIgnoredWithWarning() {
    let s = fixture(pipelineState: .idle, showAccessibilityWarning: true, updateAvailable: true)
    #expect(MenuBarController.iconState(s) == .error)
  }

  // MARK: - renderMenu golden fixtures

  @Test("renderMenu (a): idle, onboarding complete, no warning, no updater")
  func renderMenuIdle() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: fixture(pipelineState: .idle))

    let titles = menu.items.map(\.title)
    #expect(
      titles == [
        "Parakeet v3 — LLM Deactivated",  // status line
        "Version: \(AppConstants.appVersion)",
        "",  // separator
        "Open \(AppConstants.appName)",  // #3454, was "Settings..."; first, its own group
        "",  // separator
        "Start Recording",
        "Transcribe a File...",  // #2772; the two ways to get words in share a group (#3454)
        "",  // separator
        "Add to Dictionary  \u{2303}\u{2325} W",  // #2412, disabled; the chord rides in the title
        "Paste Last Dictation",  // #3106, disabled: this fixture has nothing to reuse
        "",  // separator
        "Microphone",  // #3454 submenu parent
        "Appearance",  // #1047 submenu parent
        "",  // separator
        "Help Center",  // #3454; no updater in this fixture, so no Check for Updates below it
        "",  // separator
        "Quit \(AppConstants.appName)",
      ],
      "Idle menu structure drifted. Got: \(titles)")

    // Status + version items are disabled labels.
    #expect(menu.items[0].isEnabled == false)
    #expect(menu.items[1].isEnabled == false)
    // Separators are separators.
    #expect(menu.items[2].isSeparatorItem)
    #expect(menu.items[4].isSeparatorItem)
    #expect(menu.items[7].isSeparatorItem)
    #expect(menu.items[10].isSeparatorItem)
    #expect(menu.items[13].isSeparatorItem)
    #expect(menu.items[15].isSeparatorItem)
    // #3454: Open EnviousWispr carries no key equivalent (Cmd+, means Settings); Quit carries "q".
    #expect(item(menu, id: MenuBarItemID.openApp)?.keyEquivalent == "")
    #expect(item(menu, id: MenuBarItemID.quit)?.keyEquivalent == "q")
    // Every actionable item targets the controller. Submenu parents (e.g.
    // Appearance) are excluded: AppKit assigns them a system `submenuAction:`
    // whose target is the submenu itself; their children's targeting is covered
    // by `renderMenuAppearanceSubmenu`.
    for actionable in menu.items where actionable.action != nil && actionable.submenu == nil {
      #expect(
        actionable.target as AnyObject? === controller,
        "\(actionable.title) should target the MenuBarController")
    }
  }

  @Test("renderMenu: with an updater, Check for Updates sits under Help Center (#3454)")
  func renderMenuUpdaterBelowHelpCenter() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: fixture(pipelineState: .idle, hasUpdater: true))
    let help = menu.items.firstIndex { $0.identifier == MenuBarItemID.helpCenter }
    let update = menu.items.firstIndex { $0.identifier == MenuBarItemID.checkForUpdates }
    #expect(help != nil && update == help.map { $0 + 1 })
    #expect(menu.items.last?.identifier == MenuBarItemID.quit)
    #expect(menu.items[menu.items.count - 2].isSeparatorItem)
  }

  @Test(
    "renderMenu: Microphone submenu lists Auto then the inputs, checkmark on the saved choice (#3454)",
    arguments: [
      ("", "Auto", true), ("usb-uid", "USB Mic · USB", true),
      // A saved choice no input matches (before reconciliation) checks no row, as in Settings.
      ("gone-uid", nil as String?, false),
    ] as [(String, String?, Bool)])
  func renderMenuMicrophoneSubmenu(selection: String, checkedTitle: String?, anyChecked: Bool) {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(
      into: menu,
      state: fixture(
        pipelineState: .idle,
        microphoneChoices: [
          MicrophoneMenuChoice(uid: "builtin-uid", title: "MacBook Pro Microphone · Built-in"),
          MicrophoneMenuChoice(uid: "usb-uid", title: "USB Mic · USB"),
          // No UID: its key would be Auto's "", so the menu leaves it out.
          MicrophoneMenuChoice(uid: "", title: "Nameless"),
        ],
        microphoneSelection: selection))

    let submenu = item(menu, id: MenuBarItemID.microphone)?.submenu
    #expect(
      submenu?.items.map(\.title) == ["Auto", "MacBook Pro Microphone · Built-in", "USB Mic · USB"])
    #expect(
      submenu?.items.map { $0.representedObject as? String } == ["", "builtin-uid", "usb-uid"])
    let checked = submenu?.items.filter { $0.state == .on }.map(\.title) ?? []
    #expect(checked == (anyChecked ? [checkedTitle ?? ""] : []))
    for sub in submenu?.items ?? [] {
      #expect(sub.target as AnyObject? === controller, "\(sub.title) should target the controller")
    }
  }

  @Test(
    "Microphone submenu: picking a row saves it through the shared owner, Auto included (#3454)")
  func microphoneSubmenuSavesTheChoice() async {
    let name = "ew.menuMicrophoneTest." + UUID().uuidString
    let defaults = TestDefaults.suite(name)!
    defaults.removePersistentDomain(forName: name)
    let settings = SettingsManager(defaults: defaults)
    let usb = MicrophoneMenuChoice(uid: "usb-uid", title: "USB Mic · USB")
    let choices = MicrophoneChoiceRig(connected: ["usb-uid"])
    let controller = makeController(settings: settings, microphoneChoices: choices)
    let menu = NSMenu()
    controller.renderMenu(
      into: menu, state: fixture(pipelineState: .idle, microphoneChoices: [usb]))
    let rows = item(menu, id: MenuBarItemID.microphone)?.submenu?.items ?? []
    #expect(rows.count == 2)

    perform(rows.last)
    let usbSettled = await choices.nextSettled()
    #expect(usbSettled?.0 == "usb-uid" && usbSettled?.1 == true)
    #expect(settings.preferredInputDeviceIDOverride == "usb-uid")
    #expect(settings.selectedInputDeviceUID == "usb-uid")

    perform(rows.first)
    // Auto saves at once, without asking the lane.
    #expect(settings.preferredInputDeviceIDOverride == "")
    #expect(settings.selectedInputDeviceUID == "")
  }

  @Test("Microphone submenu: a row for a mic unplugged after the menu opened saves nothing (#3479)")
  func microphoneSubmenuIgnoresAnUnpluggedMic() async {
    let name = "ew.menuMicrophoneGoneTest." + UUID().uuidString
    let defaults = TestDefaults.suite(name)!
    defaults.removePersistentDomain(forName: name)
    let settings = SettingsManager(defaults: defaults)
    let usb = MicrophoneMenuChoice(uid: "usb-uid", title: "USB Mic · USB")
    // The menu is drawn with the USB mic; by click time the system no longer lists it, even if the cached list still does.
    let choices = MicrophoneChoiceRig(connected: [])
    let controller = makeController(settings: settings, microphoneChoices: choices)
    let menu = NSMenu()
    controller.renderMenu(
      into: menu, state: fixture(pipelineState: .idle, microphoneChoices: [usb]))
    let rows = item(menu, id: MenuBarItemID.microphone)?.submenu?.items ?? []
    #expect(rows.count == 2)

    perform(rows.last)
    let settled = await choices.nextSettled()
    #expect(settled?.0 == "usb-uid" && settled?.1 == false, "the owner dropped the unplugged mic")
    #expect(settings.preferredInputDeviceIDOverride == "")
    #expect(settings.selectedInputDeviceUID == "")
  }

  @Test(
    "renderMenu: Appearance submenu checkmarks the current preference, clears the others",
    arguments: [AppearancePreference.system, .light, .dark])
  func renderMenuAppearanceSubmenu(current: AppearancePreference) {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(
      into: menu, state: fixture(pipelineState: .idle, appearancePreference: current))

    let appearance = item(menu, id: MenuBarItemID.appearance)
    #expect(appearance != nil, "Appearance item missing")
    let submenu = appearance?.submenu
    #expect(submenu?.items.map(\.title) == ["System", "Light", "Dark"])

    // Exactly the current preference is checked; the other two are off.
    for sub in submenu?.items ?? [] {
      #expect(
        sub.state
          == ((sub.representedObject as? String) == current.rawValue ? .on : .off),
        "\(sub.title) checkmark wrong for current=\(current)")
      #expect(sub.representedObject as? String != nil, "\(sub.title) must carry its rawValue")
      #expect(sub.target as AnyObject? === controller, "\(sub.title) should target the controller")
    }
  }

  /// **The property has to MEAN something, and for the life of this menu it did not.** `NSMenu`
  /// auto-enables by default, so an item with a target and an action is enabled whatever
  /// `isEnabled` says. Live UAT caught the Quick Add item rendering enabled with no selection while
  /// this file's own assertions read false — they inspect the property on a menu AppKit never
  /// validated, which is a claim about the decision and not about the menu the user sees.
  ///
  /// Asserted on the FACTORY the status item is built from, which is where the property is set —
  /// a detached `NSMenu()` would assert AppKit's default and prove nothing about our menu.
  @Test("The status-item menu does not auto-enable, so a disabled item is really disabled")
  func theMenuDoesNotAutoEnable() {
    let controller = makeController()
    let menu = MenuBarController.makeStatusMenu(delegate: controller)

    #expect(
      menu.autoenablesItems == false,
      "with auto-enabling on, every isEnabled=false in renderMenu is silently ignored")
    #expect(menu.delegate as AnyObject? === controller, "and it still repopulates on open")
  }

  /// **The rendered item follows the selection, and the empty half moved in #2465.** A disabled item
  /// over a real selection is still the door not opening at all. The empty case used to be inert
  /// unconditionally; it is now inert only where the clipboard fallback cannot run, because an empty
  /// read stopped being a fact about the user and became a fact about the app.
  @Test("The Quick Add item follows the selection, and carries it to the action")
  func theQuickAddItemFollowsTheSelection() {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)

    let empty = NSMenu()
    controller.renderMenu(
      into: empty, state: fixture(pipelineState: .idle, quickAddFallbackEnabled: false))
    let inert = item(empty, id: MenuBarItemID.quickAdd)
    #expect(inert?.title.hasPrefix("Add to Dictionary") == true)
    #expect(inert?.isEnabled == false, "with no fallback to run, an empty read IS the answer")

    let offered = NSMenu()
    controller.renderMenu(
      into: offered, state: fixture(pipelineState: .idle, quickAddFallbackEnabled: true))
    #expect(
      item(offered, id: MenuBarItemID.quickAdd)?.isEnabled == true,
      "and where it can run, the menu cannot know, so the click is what finds out")

    let ready = NSMenu()
    controller.renderMenu(
      into: ready, state: fixture(pipelineState: .idle, quickAdd: .ready("clawwed")))
    let live = item(ready, id: MenuBarItemID.quickAdd)
    #expect(live?.title.hasPrefix("Add \u{201C}clawwed\u{201D}") == true)
    #expect(live?.isEnabled == true)
    #expect(live?.target as AnyObject? === controller)
    // **No key equivalent at all.** A global hotkey is a physical key code; a key equivalent is a
    // character matched against the active layout. On AZERTY they are different keys, so an item
    // carrying one can respond to a chord that is not the user's.
    #expect(live?.keyEquivalent == "")
    #expect(live?.keyEquivalentModifierMask == [])

    perform(live)
    #expect(
      spy.fired == ["addSelectedWord:clawwed", "addSelectedWord:pid:501"],
      "the action carries the TITLE's text and the sample it came from, never a later read")
  }

  // MARK: - AI polish setup line (#3438)

  private static let openAIKeyMissing = PolishSetupWarningSubjects(
    dictation: PolishSetupPromptSubject(problem: .cloudKeyMissing(.openAI), provider: .openAI),
    summary: nil)!
  private static let claudeRefused = PolishSetupPromptSubject(
    problem: .cloudKeyRejected(.claude), provider: .claude)

  @Test("an unfinished AI polish setup adds one enabled line that opens AI Polish")
  func polishSetupLine() {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let menu = NSMenu()
    controller.renderMenu(
      into: menu, state: fixture(pipelineState: .idle, polishSetupWarning: Self.openAIKeyMissing))
    let lines = menu.items.filter { $0.identifier == MenuBarItemID.polishSetup }
    #expect(lines.count == 1)
    let line = lines.first
    #expect(line?.title == "Finish setting up AI polish")
    #expect(line?.isEnabled == true)
    // It sits in the warning area, above the Microphone submenu (#3454).
    let lineIndex = menu.items.firstIndex { $0.identifier == MenuBarItemID.polishSetup }
    let settingsIndex = menu.items.firstIndex { $0.identifier == MenuBarItemID.microphone }
    #expect(lineIndex != nil && settingsIndex != nil && lineIndex! < settingsIndex!)
    perform(line)
    #expect(spy.fired == ["openAIPolish"])
    #expect(spy.openedAIPolishFor == [Self.openAIKeyMissing])

    // No unfinished setup, or onboarding not finished: no line.
    controller.renderMenu(into: menu, state: fixture(pipelineState: .idle))
    #expect(menu.items.contains { $0.identifier == MenuBarItemID.polishSetup } == false)
    controller.renderMenu(
      into: menu,
      state: fixture(
        pipelineState: .idle, onboardingComplete: false, polishSetupWarning: Self.openAIKeyMissing))
    #expect(menu.items.contains { $0.identifier == MenuBarItemID.polishSetup } == false)
  }

  // MARK: - AI polish download line (#4845 D-F)

  @Test("a download takes the AI polish slot over the warning, after Setup only")
  func downloadLineTakesTheSlot() {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let menu = NSMenu()
    let mini = LocalPolishModelID.egOne(.mini)
    controller.renderMenu(
      into: menu,
      state: fixture(
        pipelineState: .idle, polishSetupWarning: Self.openAIKeyMissing,
        polishDownload: .downloading(model: mini, fraction: 0.42)))
    let slot = menu.items.filter {
      $0.identifier == MenuBarItemID.polishDownload || $0.identifier == MenuBarItemID.polishSetup
    }
    #expect(slot.count == 1, "the download and the warning shared the menu")
    let percent = 0.42.formatted(.percent.precision(.fractionLength(0)))
    #expect(slot.first?.title == "AI polish downloading · \(percent)")
    #expect(slot.first?.identifier == MenuBarItemID.polishDownload)
    #expect(slot.first?.image != nil)
    let lineIndex = menu.items.firstIndex { $0.identifier == MenuBarItemID.polishDownload }
    let endIndex = menu.items.firstIndex { $0.identifier == MenuBarItemID.polishSlotEnd }
    #expect(lineIndex != nil && endIndex == lineIndex.map { $0 + 1 })
    perform(slot.first)
    #expect(spy.fired == ["openAIPolishForDownload"])

    // Paused: Resume carries the exact model the line was built for.
    controller.renderMenu(
      into: menu, state: fixture(pipelineState: .idle, polishDownload: .paused(model: mini)))
    let paused = menu.items.first { $0.identifier == MenuBarItemID.polishDownload }
    #expect(paused?.title == "AI polish download paused · Resume")
    perform(paused)
    #expect(spy.resumed == [mini])

    // During Setup: nothing in the slot.
    controller.renderMenu(
      into: menu,
      state: fixture(
        pipelineState: .idle, onboardingComplete: false, polishDownload: .paused(model: mini)))
    #expect(menu.items.contains { $0.identifier == MenuBarItemID.polishDownload } == false)
  }

  @Test("the line follows the runtime: downloading, paused, nothing for verifying or a failure")
  func downloadLineRule() {
    let mini = LocalPolishModelID.egOne(.mini)
    let line = PolishDownloadMenu.line
    #expect(
      line(true, mini, .downloading(fractionCompleted: 0.3, upgrade: nil))
        == .downloading(model: mini, fraction: 0.3))
    #expect(line(true, mini, .paused) == .paused(model: mini))
    #expect(line(true, mini, .updatePaused(resumable: true, targetVersion: nil)) == .paused(model: mini))
    #expect(
      line(true, mini, .updatePaused(resumable: false, targetVersion: nil)) == nil,
      "an update that never started said paused and hid the existing warning")
    #expect(line(true, mini, .verifying) == nil, "verification alone showed a download line")
    #expect(line(true, mini, .failed(.network)) == nil, "a failure hid the existing warning")
    #expect(line(true, mini, .installed(version: nil)) == nil)
    #expect(line(false, mini, .paused) == nil, "a line showed during Setup")
    #expect(line(true, mini, nil) == nil, "a model with no runtime showed a line")
  }

  @Test("Resume starts only the model it was shown for, and only while it is still paused")
  func resumeRefusesAStaleLine() {
    let mini = LocalPolishModelID.egOne(.mini)
    var started = 0
    #expect(PolishDownloadMenu.resume(mini, selected: mini, installState: .paused) { started += 1 })
    #expect(started == 1)
    #expect(
      PolishDownloadMenu.resume(
        mini, selected: mini, installState: .updatePaused(resumable: true, targetVersion: nil)
      ) { started += 1 }, "the paused update Practice points to had no Resume")
    started -= 1
    #expect(
      !PolishDownloadMenu.resume(
        mini, selected: mini, installState: .updatePaused(resumable: false, targetVersion: nil)
      ) { started += 1 }, "an update that never started was offered as Resume")
    #expect(
      !PolishDownloadMenu.resume(mini, selected: .egOne(.full), installState: .paused) {
        started += 1
      }, "a line for another model resumed")
    #expect(
      !PolishDownloadMenu.resume(
        mini, selected: mini, installState: .downloading(fractionCompleted: 0.5, upgrade: nil)
      ) { started += 1 }, "a line no longer paused started a second transfer")
    #expect(!PolishDownloadMenu.resume(mini, selected: mini, installState: nil) { started += 1 })
    #expect(started == 1)
  }

  @Test("while the menu is open the slot moves: percent, paused to downloading, back to the warning")
  func openMenuTickRefreshesTheSlot() throws {
    let spy = ActionSpy()
    let settings = SettingsManager(
      defaults: try #require(TestDefaults.suite("ew.tests.menu-polish-tick.\(UUID())")))
    settings.onboardingState = .completed
    let controller = makeController(spy: spy, settings: settings)
    let menu = NSMenu()
    let mini = LocalPolishModelID.egOne(.mini)
    spy.polishSetupWarning = Self.openAIKeyMissing
    spy.polishDownload = .paused(model: mini)
    controller.renderMenu(
      into: menu,
      state: fixture(
        pipelineState: .idle, polishSetupWarning: Self.openAIKeyMissing,
        polishDownload: .paused(model: mini)))
    let countBefore = menu.items.count
    let unrelatedBefore = (spy.lastDictationReads, spy.microphoneChoiceReads, spy.meetingFactReads)
    func slot() -> [NSMenuItem] {
      menu.items.filter {
        $0.identifier == MenuBarItemID.polishDownload || $0.identifier == MenuBarItemID.polishSetup
      }
    }
    spy.polishDownload = .downloading(model: mini, fraction: 0.1)
    controller.refreshPolishSlot(in: menu)
    #expect(slot().map(\.title) == ["AI polish downloading · \(0.1.formatted(.percent.precision(.fractionLength(0))))"])
    spy.polishDownload = .downloading(model: mini, fraction: 0.55)
    controller.refreshPolishSlot(in: menu)
    #expect(slot().map(\.title) == ["AI polish downloading · \(0.55.formatted(.percent.precision(.fractionLength(0))))"])
    // The download ends: the warning it covered comes back in the same place.
    spy.polishDownload = nil
    controller.refreshPolishSlot(in: menu)
    #expect(slot().map(\.identifier) == [MenuBarItemID.polishSetup])
    #expect(menu.items.count == countBefore, "the tick added or lost an item")
    // Nothing left to show: the slot empties, and a new download comes back before its separator.
    spy.polishSetupWarning = nil
    controller.refreshPolishSlot(in: menu)
    #expect(slot().isEmpty && menu.items.count == countBefore - 1)
    spy.polishDownload = .paused(model: mini)
    controller.refreshPolishSlot(in: menu)
    let index = menu.items.firstIndex { $0.identifier == MenuBarItemID.polishDownload }
    let end = menu.items.firstIndex { $0.identifier == MenuBarItemID.polishSlotEnd }
    #expect(index != nil && end == index.map { $0 + 1 })
    // Six ticks read only the slot's own facts: Last Dictation, the microphones and the meeting
    // block were not sampled again.
    #expect(
      (spy.lastDictationReads, spy.microphoneChoiceReads, spy.meetingFactReads) == unrelatedBefore,
      "the polish tick resampled unrelated menu inputs")
  }

  @Test("a click reports what the line showed, even after the setup was finished meanwhile")
  func polishSetupLineReportsWhatItShowed() {
    let spy = ActionSpy()
    spy.polishSetupWarning = Self.openAIKeyMissing
    let controller = makeController(spy: spy)
    let menu = NSMenu()
    controller.renderMenu(
      into: menu, state: fixture(pipelineState: .idle, polishSetupWarning: Self.openAIKeyMissing))
    let line = menu.items.first { $0.identifier == MenuBarItemID.polishSetup }
    #expect(line != nil)
    // The key is saved while the menu is open: the live reader now says nothing is wrong, and
    // the click must not ask it again.
    spy.polishSetupWarning = nil
    perform(line)
    #expect(spy.openedAIPolishFor == [Self.openAIKeyMissing])
  }

  @Test("#4721: one line names meeting summaries, or both engines, and reports what it showed")
  func summaryAndBothLines() throws {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let menu = NSMenu()
    let summaryOnly = try #require(
      PolishSetupWarningSubjects(dictation: nil, summary: Self.claudeRefused))
    let both = try #require(
      PolishSetupWarningSubjects(dictation: Self.openAIKeyMissing.dictation, summary: Self.claudeRefused))

    controller.renderMenu(into: menu, state: fixture(pipelineState: .idle, polishSetupWarning: summaryOnly))
    var lines = menu.items.filter { $0.identifier == MenuBarItemID.polishSetup }
    #expect(lines.count == 1)
    #expect(lines.first?.title == "Finish setting up meeting summaries")
    #expect(lines.first?.image?.accessibilityDescription == "Finish setting up meeting summaries")
    perform(lines.first)
    #expect(spy.openedAIPolishFor == [summaryOnly])
    #expect(summaryOnly.destination == .meetings(.summaries))

    controller.renderMenu(into: menu, state: fixture(pipelineState: .idle, polishSetupWarning: both))
    lines = menu.items.filter { $0.identifier == MenuBarItemID.polishSetup }
    #expect(lines.count == 1)
    #expect(lines.first?.title == "Finish setting up AI polish and meeting summaries")
    perform(lines.first)
    #expect(spy.openedAIPolishFor == [summaryOnly, both])
    #expect(both.destination == .aiPolish)
    // Dictation alone keeps today's words, icon description and destination.
    #expect(Self.openAIKeyMissing.destination == .aiPolish)
    #expect(PolishSetupWarningSubjects(dictation: nil, summary: nil) == nil)
  }

  @Test("the AI polish setup line never changes the menu bar icon")
  func polishSetupLeavesTheIconAlone() {
    for pipelineState in [PipelineState.idle, .recording] {
      #expect(
        MenuBarController.iconState(fixture(pipelineState: pipelineState))
          == MenuBarController.iconState(
            fixture(pipelineState: pipelineState, polishSetupWarning: Self.openAIKeyMissing)))
    }
  }

  // MARK: - Paste Last Dictation (#3106)

  @Test("Paste Last Dictation sits directly under Quick Add, disabled when nothing may be reused")
  func pasteLastRowPlacementAndDisabledState() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: fixture(pipelineState: .idle))

    let quickAddIndex = menu.items.firstIndex { $0.identifier == MenuBarItemID.quickAdd }
    let pasteIndex = menu.items.firstIndex { $0.identifier == MenuBarItemID.pasteLast }
    #expect(quickAddIndex != nil && pasteIndex == quickAddIndex.map { $0 + 1 })
    let paste = pasteIndex.map { menu.items[$0] }
    #expect(paste?.title == "Paste Last Dictation")
    #expect(paste?.isEnabled == false, "History has nothing to reuse")
    #expect(paste?.keyEquivalent == "" && paste?.keyEquivalentModifierMask == [])
    if let pasteIndex, menu.items.indices.contains(pasteIndex + 1) {
      #expect(
        menu.items[pasteIndex + 1].indentationLevel == 0, "no preview row without a dictation")
    }
  }

  @Test("With a dictation: a disabled first-line preview under the item, and the chord text")
  func pasteLastRowPreviewAndChord() throws {
    let controller = makeController()
    let menu = NSMenu()
    var state = fixture(pipelineState: .idle)
    let rowID = UUID()
    state.lastDictation = LastDictationMenuState(
      rowID: rowID,
      preview: LastDictationMenuState.preview(
        of: "Send the draft to Maya tomorrow morning please\nSecond line"),
      target: nil)
    state.pasteLastShortcut = "\u{2303}\u{2318} V"
    controller.renderMenu(into: menu, state: state)

    let pasteIndex = try #require(
      menu.items.firstIndex { $0.identifier == MenuBarItemID.pasteLast })
    let paste = menu.items[pasteIndex]
    #expect(paste.title == "Paste Last Dictation  \u{2303}\u{2318} V")
    #expect(paste.isEnabled)
    let preview = menu.items[pasteIndex + 1]
    #expect(preview.title == "Send the draft to Maya tomorro\u{2026}", "first line, 30 characters")
    #expect(preview.isEnabled == false)
    #expect(paste.accessibilityLabel()?.contains(preview.title) == true, "VoiceOver hears it")
  }

  @Test("The preview takes only the first line and bounds it at 30 characters")
  func pasteLastPreviewRule() {
    #expect(LastDictationMenuState.preview(of: "short") == "short")
    #expect(LastDictationMenuState.preview(of: "one\ntwo") == "one")
    #expect(LastDictationMenuState.preview(of: "one\r\ntwo") == "one")
    #expect(
      LastDictationMenuState.preview(of: "\n\nopens with a newline\nsecond")
        == "opens with a newline",
      "a leading blank line previews the words, not an empty row")
    let exactly30 = String(repeating: "a", count: 30)
    #expect(LastDictationMenuState.preview(of: exactly30) == exactly30)
    #expect(
      LastDictationMenuState.preview(of: exactly30 + "b") == exactly30 + "\u{2026}")
  }

  @Test("Choosing the item carries the row id and target sampled at menu-open, never the text")
  func pasteLastRowCarriesItsSample() {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let menu = NSMenu()
    var state = fixture(pipelineState: .idle)
    let rowID = UUID()
    let target = NSRunningApplication.current
    state.lastDictation = LastDictationMenuState(rowID: rowID, preview: "hello", target: target)
    controller.renderMenu(into: menu, state: state)

    perform(item(menu, id: MenuBarItemID.pasteLast))
    #expect(
      spy.fired == ["pasteLastDictation:\(rowID.uuidString):\(target.processIdentifier)"])
  }

  @Test("The chord text appears only while Paste Last owns its chord")
  func pasteLastChordLabelFollowsOwnership() {
    #expect(
      MenuBarController.shortcutLabel(for: .pasteLast, bindings: .shipped) == "\u{2303}\u{2318} V")
    var moved = ShortcutBindings.shipped
    moved.record = .keyboard(keyCode: ModifierKeyCodes.rightCommand, modifiers: [])
    #expect(MenuBarController.shortcutLabel(for: .pasteLast, bindings: moved) == nil)
  }

  // Re-homed from `QuickAddMenuItemTests`, which owns the PURE title decisions and has no
  // controller, no fixture and no way to click anything. `the-rig-decides-where-a-test-lives`: this
  // case needs a rendered menu and an action spy, and those live here.
  /// The pairing: what the menu SHOWS is normalised, what the action CARRIES is not.
  @Test("The action receives the original selection, newline and all")
  func theActionCarriesTheUnmodifiedSelection() {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let menu = NSMenu()
    controller.renderMenu(
      into: menu, state: fixture(pipelineState: .idle, quickAdd: .ready("clawwed\nmachine")))

    let row = item(menu, id: MenuBarItemID.quickAdd)
    #expect(
      row?.title.hasPrefix("Add \u{201C}clawwed machine\u{201D}") == true, "the TITLE is collapsed")
    perform(row)
    #expect(
      spy.fired == ["addSelectedWord:clawwed\nmachine", "addSelectedWord:pid:501"],
      "the ACTION carries the original, because that is what the user selected")
  }

  /// **The shortcut is user-editable, so advertising a hard-coded one teaches a lie after a
  /// rebind.** Shown as text rather than as a key equivalent — see `shortcutLabel`.
  @Test("A rebound shortcut is what the menu advertises")
  func theMenuFollowsTheConfiguredBinding() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(
      into: menu,
      state: fixture(
        pipelineState: .idle, quickAdd: .ready("clawwed"), quickAddShortcut: "\u{2318}\u{21E7} J"))

    let row = item(menu, id: MenuBarItemID.quickAdd)
    #expect(row?.title == "Add \u{201C}clawwed\u{201D}  \u{2318}\u{21E7} J")
    #expect(row?.keyEquivalent == "", "never a key equivalent, whatever the binding")
  }

  /// **Nothing rather than an approximation.** A menu that teaches no shortcut is recoverable; one
  /// that teaches a chord the user reassigned is not, because they have no reason to doubt it.
  @Test("An unrepresentable chord advertises nothing at all")
  func anUnrepresentableChordShowsNothing() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(
      into: menu,
      state: fixture(pipelineState: .idle, quickAdd: .ready("clawwed"), quickAddShortcut: nil))

    #expect(
      item(menu, id: MenuBarItemID.quickAdd)?.title == "Add \u{201C}clawwed\u{201D}",
      "the title carries no trailing hint")
  }

  /// Every case is paired with its opposite, or a function that returned nil for everything would
  /// look exactly like this one passing.
  private static func label(
    _ keyCode: UInt16, _ modifiers: NSEvent.ModifierFlags,
    record: (UInt16, NSEvent.ModifierFlags) = (49, []),
    cancel: (UInt16, NSEvent.ModifierFlags) = (53, [])
  ) -> String? {
    var bindings = ShortcutBindings.shipped
    bindings.record = .keyboard(keyCode: record.0, modifiers: record.1)
    bindings.cancel = .keyboard(keyCode: cancel.0, modifiers: cancel.1)
    bindings.quickAdd = .keyboard(keyCode: keyCode, modifiers: modifiers)
    return MenuBarController.shortcutLabel(for: .quickAdd, bindings: bindings)
  }

  /// The mapping itself: what is worth showing, and what is not.
  @Test("An unknown key code advertises nothing rather than `Key 999`")
  func onlyKnownChordsAreAdvertised() {
    #expect(Self.label(13, [.control, .option]) == "\u{2303}\u{2325} W")
    #expect(Self.label(999, [.command]) == nil)
    // A modifier-only chord is named by its own table and is still advertised (#3142: the check
    // is the typed key lookup, not the text of the `Key <n>` fallback).
    #expect(Self.label(61, []) == "Right \u{2325}")
  }

  /// **A chord another role owns must not be advertised here, and this is worse than a dead hint.**
  /// `ShortcutMatcher.role` gives Record priority on a shared binding and
  /// `HotkeyService.mayHoldItsChord` unregisters Quick Add while a same-binding Cancel is
  /// armed — so the advertised chord can START OR CANCEL A RECORDING. This menu exists because the
  /// shortcut can fail; sending the user to the heart path instead is the one lie it must not tell.
  /// Cloud review, PR #2427.
  /// **Ownership is decided on the CARBON-EFFECTIVE modifiers, not the raw flags.**
  /// `HotkeyService.carbonModifiers` keeps only Command/Option/Control/Shift, so a binding recorded
  /// with Caps Lock, Function or Numeric Pad set is the SAME CHORD to Carbon as one without —
  /// Record registers first, Quick Add's registration fails, and a raw comparison would call the
  /// binding uncontested and advertise a dead chord. Cloud review, PR #2427, on the first version
  /// of this guard.
  @Test("A chord that differs only in a modifier Carbon drops is still contested")
  func modifiersAreComparedAsCarbonSeesThem() {
    // Quick Add carries an extra bit Carbon discards; Record does not. Same chord in practice.
    #expect(Self.label(49, [.command, .capsLock], record: (49, [.command])) == nil)
    // And the other direction, so this is not a rule about which side carries the extra bit.
    #expect(Self.label(49, [.command], record: (49, [.command, .function])) == nil)
    #expect(Self.label(53, [.control, .numericPad], cancel: (53, [.control])) == nil)

    // Paired: a modifier Carbon DOES register still separates two bindings, or the masking would
    // have swallowed every real difference and called everything contested.
    #expect(Self.label(49, [.command, .shift], record: (49, [.command])) != nil)
  }

  /// **A BARE MODIFIER the record chord reserves is not Quick Add's either, and no comparison of
  /// the two bindings can see it.** Quick Add on bare Left Command with Record on Command-D are
  /// different bindings by every equality this file used to apply — yet `ShortcutMatcher.role`
  /// returns nil for that press, because a bare Command is indistinguishable from the start of the
  /// record chord and accepting it would open a panel that takes key focus while the user is trying
  /// to dictate. Third round on this one root, and the reason the label now ASKS the dispatcher
  /// instead of re-deriving the rules. Cloud review, PR #2427.
  @Test("A bare modifier the record chord reserves is not advertised")
  func aBareModifierReservedByRecordIsNotAdvertised() {
    // Record is Command-D (key code 2), Quick Add is bare Left Command.
    #expect(Self.label(ModifierKeyCodes.leftCommand, [], record: (2, [.command])) == nil)
    #expect(Self.label(ModifierKeyCodes.rightCommand, [], record: (2, [.command])) == nil)

    // Paired: with the record chord NOT needing Command, the same bare key is genuinely Quick
    // Add's and must still be advertised — or this guard would silence every bare modifier.
    #expect(Self.label(ModifierKeyCodes.leftCommand, [], record: (2, [.option])) != nil)
  }

  /// **A CHORD is intercepted by a bare-modifier role, which is the mirror of the case above and
  /// the reason `isBareModifier` does not partition the dispatch paths.** Pressing Command-W emits
  /// the Command press first, and the modifier monitor routes every bare modifier press through
  /// `ShortcutMatcher.role` before the W reaches Carbon — so Record on bare Command means the user
  /// starts a recording while following this hint. Fourth round on this root; cloud review, #2427.
  @Test("A chord whose modifier a bare role owns is not advertised")
  func aChordInterceptedByABareModifierIsNotAdvertised() {
    // Quick Add Command-W (key code 13), Record on bare Left Command.
    #expect(Self.label(13, [.command], record: (ModifierKeyCodes.leftCommand, [])) == nil)
    // Cancel too — it holds its bare modifier for the whole of every recording.
    #expect(Self.label(13, [.command], cancel: (ModifierKeyCodes.rightCommand, [])) == nil)
    // A chord needing SEVERAL modifiers is intercepted if ANY of them is claimed.
    #expect(
      Self.label(13, [.command, .option], record: (ModifierKeyCodes.leftOption, [])) == nil,
      "the option half is enough; the chord never completes")

    // Paired, or this would silence every chord the moment any bare binding existed: a bare role on
    // a modifier the chord does NOT need leaves the hint honest.
    #expect(Self.label(13, [.command], record: (ModifierKeyCodes.leftOption, [])) != nil)
    #expect(
      Self.label(13, [.control, .option], cancel: (ModifierKeyCodes.leftCommand, [])) != nil,
      "cancel owns Command; this chord needs Control and Option")
  }

  /// Cancel takes a shared chord for the whole of every recording, so a label promising it is a
  /// promise we cannot keep even though the binding is Quick Add's most of the time.
  @Test("A chord cancel takes during recording is not advertised")
  func aChordCancelClaimsIsNotAdvertised() {
    #expect(Self.label(53, [.control], cancel: (53, [.control])) == nil)
    #expect(Self.label(53, [.control], cancel: (53, [.command])) != nil)
  }

  /// #3106: the ownership rule now asks EVERY higher role in both prefix directions. Two cases the
  /// old rule advertised and the new one withholds, each with its paired accepted case.
  @Test(
    "A bare Quick Add an armed Cancel chord needs, and an Fn chord a bare Globe Record takes, are not advertised"
  )
  func newlyRefusedPrefixCases() {
    // Bare Left Command Quick Add; Cancel is Command-Period. During a recording the Command press on
    // the way to cancelling would open the Quick Add panel. Old answer: advertised.
    #expect(Self.label(ModifierKeyCodes.leftCommand, [], cancel: (47, [.command])) == nil)
    #expect(Self.label(ModifierKeyCodes.leftCommand, [], cancel: (47, [.control])) != nil)

    // Record on bare Globe; Quick Add is Fn-Control-W. The Globe press starts a recording before
    // the W arrives. Old answer: advertised, because the label only looked at the four modifiers
    // Carbon keeps.
    #expect(Self.label(13, [.function, .control], record: (ModifierKeyCodes.globe, [])) == nil)
    #expect(Self.label(13, [.control], record: (ModifierKeyCodes.globe, [])) != nil)
  }

  @Test("A chord Record or Cancel owns is not advertised as Quick Add's")
  func acontestedChordIsNotAdvertised() {
    // The shipped default is uncontested and still shows, so the guard cannot be a blanket nil.
    //
    // **ASKED AGAINST THE OTHER TWO SHIPPED DEFAULTS, not against this file's `label` fallbacks,
    // and that is the whole point of the row.** `label` defaults `record` to key code 49 — Space,
    // which is not a modifier key at all, so `isBareModifier` is false and the bare-modifier
    // interception branch above cannot fire. Read at that constant this row asserted "the shipped
    // chord is nobody else's" against a Record key no install has ever had, and it passed for the
    // whole time the real pair was broken: Record ships as bare Right Option, Quick Add shipped as
    // Control-Option-W, and the Option half is Record's (founder report, 2026-09-02, fixed by
    // moving the default to Control-Shift-W).
    //
    // Every value is read from `ShortcutRole` rather than written out, so the row asks about
    // whatever we currently ship instead of about three numbers that were true when it was typed.
    #expect(
      Self.label(
        ShortcutRole.quickAdd.defaultKeyCode, ShortcutRole.quickAdd.defaultModifiers,
        record: (ShortcutRole.record.defaultKeyCode, ShortcutRole.record.defaultModifiers),
        cancel: (ShortcutRole.cancel.defaultKeyCode, ShortcutRole.cancel.defaultModifiers)) != nil,
      "the three shipped defaults must not contend with each other")

    #expect(Self.label(49, [], record: (49, [])) == nil, "Record owns this chord")
    #expect(Self.label(53, [], cancel: (53, [])) == nil, "Cancel owns this chord")

    // MODIFIERS are half the identity: the same key code under a different chord is a different
    // shortcut, and refusing it too would silence a hint that is perfectly honest.
    #expect(
      Self.label(49, [.control, .option], record: (49, [])) != nil,
      "same key, different chord — not a collision")
    #expect(
      Self.label(49, [], record: (49, [.command])) != nil,
      "and the other way round, or the check is comparing key codes alone")
  }

  /// The title composer, paired so a missing hint cannot leave trailing whitespace.
  @Test("The chord is appended, and its absence leaves the title untouched")
  func theTitleCarriesTheChord() {
    #expect(
      MenuBarController.quickAddTitle(base: "Add to Dictionary", shortcut: "\u{2303}\u{2325} W")
        == "Add to Dictionary  \u{2303}\u{2325} W")
    #expect(
      MenuBarController.quickAddTitle(base: "Add to Dictionary", shortcut: nil)
        == "Add to Dictionary")
    #expect(
      MenuBarController.quickAddTitle(base: "Add to Dictionary", shortcut: "")
        == "Add to Dictionary", "an empty hint must not leave trailing spaces")
  }

  @Test("renderMenu (b): recording → Stop Recording, record item enabled")
  func renderMenuRecording() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: fixture(pipelineState: .recording))

    let record = item(menu, id: MenuBarItemID.record)
    #expect(record?.title == "Stop Recording")
    // Record item is enabled while recording (so the user can stop).
    #expect(record?.isEnabled == true)
  }

  @Test("renderMenu: record item disabled mid-pipeline (transcribing)")
  func renderMenuRecordDisabledWhileTranscribing() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: fixture(pipelineState: .transcribing))
    // isActive && !isRecording → record item disabled.
    let record = item(menu, id: MenuBarItemID.record)
    #expect(record?.title == "Start Recording")
    #expect(record?.isEnabled == false)
  }

  @Test("renderMenu (c): onboarding incomplete → Setup Required item on top")
  func renderMenuOnboardingIncomplete() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(
      into: menu, state: fixture(pipelineState: .idle, onboardingComplete: false))

    #expect(menu.items.first?.title == "Setup Required: Continue Setup…")
    #expect(menu.items.first?.target as AnyObject? === controller)
    #expect(menu.items[1].isSeparatorItem)
  }

  @Test("renderMenu (d): accessibility warning → Paste disabled item")
  func renderMenuAccessibilityWarning() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(
      into: menu, state: fixture(pipelineState: .idle, showAccessibilityWarning: true))

    let warning = item(menu, id: MenuBarItemID.accessibilityWarning)
    #expect(warning?.title == "Paste disabled — Accessibility required")
    #expect(warning?.target as AnyObject? === controller)
  }

  @Test("renderMenu (d1): stuck shortcut → its own warning title, same Permissions action, red icon")
  func renderMenuStuckShortcutWarning() {
    // #4532 W1'': Accessibility reads allowed, but the dictation shortcut cannot listen.
    let controller = makeController()
    let menu = NSMenu()
    var state = fixture(pipelineState: .idle, showAccessibilityWarning: true)
    state.accessibilityWarningLine = .stuck
    controller.renderMenu(into: menu, state: state)

    let warning = item(menu, id: MenuBarItemID.accessibilityWarning)
    #expect(warning?.title == "Shortcut not responding: fix Accessibility")
    #expect(warning?.action == NSSelectorFromString("openPermissionsAction"))
    #expect(warning?.target as AnyObject? === controller)
    #expect(MenuBarController.iconState(state) == .error)
  }

  @Test("renderMenu (d3): Choose Apps → the History sentence for the key kind, Permissions, red icon")
  func renderMenuChooseAppsWarning() {
    // #4923: when this fails, a Choose Apps user sees the stuck-shortcut line, the wrong sentence
    // for a one-key or key-combination shortcut, or no red icon.
    typealias C = MenuBarController
    #expect(C.accessibilityWarningLine(.limited, keyIsBareModifier: true) == .limited(keyIsBareModifier: true))
    #expect(C.accessibilityWarningLine(.stuckWillRestart, keyIsBareModifier: true) == .stuck)
    #expect(C.accessibilityWarningLine(.stuckOpensSettings, keyIsBareModifier: false) == .stuck)
    #expect(C.accessibilityWarningLine(.notAllowed, keyIsBareModifier: true) == .notAllowed)
    for (bare, title) in [(true, "Your dictation key is blocked."), (false, "Paste is blocked in some apps.")] {
      let controller = makeController()
      let menu = NSMenu()
      var state = fixture(pipelineState: .idle, showAccessibilityWarning: true)
      state.accessibilityWarningLine = C.accessibilityWarningLine(.limited, keyIsBareModifier: bare)
      controller.renderMenu(into: menu, state: state)
      let warning = item(menu, id: MenuBarItemID.accessibilityWarning)
      #expect(warning?.title == title)
      #expect(warning?.action == NSSelectorFromString("openPermissionsAction"))
      #expect(C.iconState(state) == .error)
      var recording = fixture(pipelineState: .recording, showAccessibilityWarning: true)
      recording.accessibilityWarningLine = state.accessibilityWarningLine
      #expect(C.iconState(recording) == .recording, "a running take keeps its own icon")
    }
  }

  @Test("renderMenu (d2): microphone warning → Dictation disabled item")
  func renderMenuMicrophoneWarning() {
    // #2549
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(
      into: menu, state: fixture(pipelineState: .idle, showMicrophoneWarning: true))

    let warning = item(menu, id: MenuBarItemID.microphoneWarning)
    #expect(warning?.title == "Dictation disabled — Microphone access required")
    #expect(warning?.target as AnyObject? === controller)
  }

  @Test("renderMenu (d3): both Accessibility and microphone warnings can show together")
  func renderMenuBothWarnings() {
    // #2549 — no special-cased interaction; each row renders independently.
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(
      into: menu,
      state: fixture(
        pipelineState: .idle, showAccessibilityWarning: true, showMicrophoneWarning: true))

    #expect(item(menu, id: MenuBarItemID.accessibilityWarning) != nil)
    #expect(item(menu, id: MenuBarItemID.microphoneWarning) != nil)
  }

  @Test("renderMenu (e): hasUpdater → Check for Updates targets SparkleUpdateController")
  func renderMenuCheckForUpdates() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: fixture(pipelineState: .idle, hasUpdater: true))

    let updateItem = item(menu, id: MenuBarItemID.checkForUpdates)
    #expect(updateItem?.title == "Check for Updates…")
    #expect(updateItem != nil, "hasUpdater=true must render the Check for Updates item")
    // PR-B.1 wiring preserved: the item targets the Sparkle controller, NOT
    // the MenuBarController.
    #expect(updateItem?.target is SparkleUpdateController)
    #expect(updateItem?.target as AnyObject? !== controller)
    #expect(
      updateItem?.action == #selector(SparkleUpdateController.openUpdateCheckFromMenu(_:)))
  }

  @Test(
    "renderMenu: update available + install enabled → versioned Install item targets controller")
  func renderMenuUpdateInstallEnabled() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(
      into: menu,
      state: fixture(
        pipelineState: .idle, updateAvailable: true, updateDisplayVersion: "2.1.4",
        installEnabled: true))

    let installItem = item(menu, id: MenuBarItemID.installUpdate)
    #expect(
      installItem?.title == "Update ready: Install v2.1.4",
      "Enabled update item must show the version")
    #expect(installItem?.isEnabled == true)
    #expect(installItem?.target as AnyObject? === controller)
  }

  @Test("renderMenu: update available but dictation active → disabled finish-dictating item")
  func renderMenuUpdateInstallDisabledWhileDictating() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(
      into: menu,
      state: fixture(
        pipelineState: .recording, updateAvailable: true, updateDisplayVersion: "2.1.4",
        installEnabled: false))

    let blocked = item(menu, id: MenuBarItemID.installUpdate)
    #expect(
      blocked?.title == "Update ready: finish dictating to install",
      "Disabled item must explain why install is blocked")
    #expect(blocked?.isEnabled == false)
  }

  @Test("renderMenu: no update → no install item")
  func renderMenuNoUpdateNoItem() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: fixture(pipelineState: .idle))
    #expect(item(menu, id: MenuBarItemID.installUpdate) == nil)
    #expect(menu.items.allSatisfy { !$0.title.hasPrefix("Update ready") })
  }

  @Test("renderMenu: auto-stop indicator appears when vadAutoStop is on")
  func renderMenuAutoStop() {
    let controller = makeController()
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: fixture(pipelineState: .idle, vadAutoStop: true))
    #expect(item(menu, "Auto-stop on silence: On") != nil)
  }

  // MARK: - Action dispatch

  @Test("menu actions dispatch into the injected MenuBarActions closures")
  func actionsDispatch() async {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let menu = NSMenu()
    controller.renderMenu(
      into: menu, state: fixture(pipelineState: .idle, onboardingComplete: false))

    perform(item(menu, id: MenuBarItemID.continueSetup))
    #expect(spy.fired == ["continueOnboarding"])

    perform(item(menu, id: MenuBarItemID.openApp))
    #expect(spy.fired == ["continueOnboarding", "openMainWindow"])

    // #2772: the drop-down entry opens the window on the Transcribe a File page.
    perform(item(menu, id: MenuBarItemID.transcribeFile))
    #expect(spy.fired == ["continueOnboarding", "openMainWindow", "openTranscribeFile"])

    // #3454: Help Center opens the help website.
    perform(item(menu, id: MenuBarItemID.helpCenter))
    #expect(
      spy.fired == ["continueOnboarding", "openMainWindow", "openTranscribeFile", "openHelpCenter"])

    perform(item(menu, id: MenuBarItemID.quit))
    #expect(
      spy.fired == [
        "continueOnboarding", "openMainWindow", "openTranscribeFile", "openHelpCenter", "quit",
      ])

    // toggleRecording dispatches through an async Task — yield so it runs.
    perform(item(menu, id: MenuBarItemID.record))
    await Task.yield()
    await Task.yield()
    #expect(spy.fired.contains("toggleRecording"))
  }

  @Test("the finished-file card's Open is in the menu while that card is up")
  func fileNoticeItem() {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    func rendered() -> NSMenu {
      let menu = NSMenu()
      controller.renderMenu(into: menu, state: fixture(pipelineState: .idle))
      return menu
    }
    #expect(item(rendered(), id: MenuBarItemID.fileNotice) == nil)
    for end in [FileImportCoordinator.RunEnd.ready, .needsAttention] {
      spy.fileNotice = .init(fileName: "a.m4a", end: end)
      perform(item(rendered(), id: MenuBarItemID.fileNotice))
    }
    #expect(spy.fired == ["openFileNotice", "openFileNotice"])
  }

  // MARK: - EnviousMeet (#3972 §3.8)

  @Test("idle meeting stays below Transcribe a File; active phases promote to the top (#5741)")
  func meetingItemTitles() throws {
    let controller = makeController(spy: ActionSpy())
    let started = Date(timeIntervalSince1970: 1_000)
    let id = UUID()
    let cases: [(MeetingCoordinator.Phase, String, Bool, Bool)] = [
      (.idle, "Start Meeting Recording", true, false),
      (.starting, "Starting Meeting Recording", false, true),
      (.recording(meetingID: id, startedAt: started), "Stop Meeting Recording", true, true),
      (.stopping(meetingID: id), "Saving Meeting Recording", false, true),
    ]
    for (phase, title, enabled, promoted) in cases {
      var state = fixture(pipelineState: .idle)
      state.meetingItems = MeetingsPresentation.menuItems(
        .init(phase: phase, callSound: .captured), now: started.addingTimeInterval(754))
      let menu = NSMenu()
      controller.renderMenu(into: menu, state: state)
      let meeting = item(menu, id: MenuBarItemID.meeting)
      #expect(meeting?.title == title)
      #expect(meeting?.isEnabled == enabled, "\(title)")
      let recording = title == "Stop Meeting Recording"
      if promoted {
        let openApp = try #require(menu.items.firstIndex { $0.identifier == MenuBarItemID.openApp })
        let meetingIndex = try #require(menu.items.firstIndex { $0.identifier == MenuBarItemID.meeting })
        #expect(meetingIndex < openApp)
        #expect(menu.items[meetingIndex + 1].isSeparatorItem)
      } else {
        let transcribe = try #require(menu.items.firstIndex { $0.identifier == MenuBarItemID.transcribeFile })
        let meetingIndex = try #require(menu.items.firstIndex { $0.identifier == MenuBarItemID.meeting })
        #expect(transcribe + 1 == meetingIndex)
      }
      #expect(
        (item(menu, id: MenuBarItemID.meetingElapsed)?.title == "Recording for 12:34") == recording)
      #expect(item(menu, id: MenuBarItemID.meetingElapsed)?.isEnabled != true)
      #expect(
        (item(menu, id: MenuBarItemID.meetingCallSound)?.title == "Recording the call sound")
          == recording)
      #expect(
        (item(menu, id: MenuBarItemID.meetingShowLive)?.title == "Open Live Meeting & Notes")
          == recording)
      #expect((item(menu, id: MenuBarItemID.meetingShowLive)?.isEnabled == true) == recording)
      if recording {
        let top = Array(menu.items.prefix(6))
        #expect(
          top.map(\.identifier) == [
            MenuBarItemID.meetingShowLive, MenuBarItemID.meetingElapsed,
            MenuBarItemID.meetingCallSound, nil, MenuBarItemID.meeting, nil,
          ])
        #expect(top[3].isSeparatorItem && top[5].isSeparatorItem)
      }
    }
    // Before EnviousMeet exists there is no item at all.
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: fixture(pipelineState: .idle))
    #expect(item(menu, id: MenuBarItemID.meeting) == nil)
  }

  @Test("a stopped meeting's transcript work promotes to the top and opens History")
  func meetingProcessingLines() async throws {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let id = UUID()
    var state = fixture(pipelineState: .idle)
    state.meetingItems = MeetingsPresentation.menuItems(
      .init(
        phase: .idle,
        processing: .init(meetingID: id, stage: .transcribing(track: .microphone, fraction: 0.42))),
      now: Date())
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: state)
    #expect(item(menu, id: MenuBarItemID.meeting)?.title == "Start Meeting Recording")
    #expect(
      item(menu, id: MenuBarItemID.meetingProcessing)?.title == "Writing the transcript (42%)")
    #expect(item(menu, id: MenuBarItemID.meetingProcessing)?.isEnabled == false)
    let show = try #require(
      menu.items.firstIndex { $0.identifier == MenuBarItemID.meetingShowInHistory })
    let openApp = try #require(menu.items.firstIndex { $0.identifier == MenuBarItemID.openApp })
    #expect(show == 2 && show < openApp && menu.items[show + 1].isSeparatorItem)
    perform(item(menu, id: MenuBarItemID.meetingShowInHistory))
    #expect(spy.shownMeetings == [id])
  }

  @Test("Setup Required and overlay card still outrank a promoted active meeting (#5741)")
  func meetingPromotionPrecedence() throws {
    let controller = makeController(spy: ActionSpy())
    let started = Date(timeIntervalSince1970: 1_000)
    var state = fixture(
      pipelineState: .idle, onboardingComplete: false, updateAvailable: true, installEnabled: true)
    state.overlayCard = OverlayCardMenu(
      presentation: PresentationID(rawValue: UUID()), title: "Card title",
      choices: [.init(title: "Answer", action: .dismissPolishSetup)])
    state.meetingItems = MeetingsPresentation.menuItems(
      .init(phase: .recording(meetingID: UUID(), startedAt: started)), now: started)
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: state)
    let setup = try #require(menu.items.firstIndex { $0.identifier == MenuBarItemID.continueSetup })
    let card = try #require(menu.items.firstIndex { $0.identifier == MenuBarItemID.overlayCardChoice })
    let showLive = try #require(
      menu.items.firstIndex { $0.identifier == MenuBarItemID.meetingShowLive })
    let stop = try #require(menu.items.firstIndex { $0.identifier == MenuBarItemID.meeting })
    let update = try #require(menu.items.firstIndex { $0.identifier == MenuBarItemID.installUpdate })
    #expect(setup < card && card < showLive && showLive < stop && stop < update)
  }

  @Test("Open Live Meeting & Notes opens History on the recording meeting")
  func meetingShowLive() {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let id = UUID()
    var state = fixture(pipelineState: .idle)
    state.meetingItems = MeetingsPresentation.menuItems(
      .init(phase: .recording(meetingID: id, startedAt: Date())), now: Date())
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: state)
    perform(item(menu, id: MenuBarItemID.meetingShowLive))
    #expect(spy.shownMeetings == [id])
  }

  @Test("while the menu is open the recording time moves, and nothing else changes")
  func meetingLinesTick() {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let started = Date(timeIntervalSince1970: 1_000)
    let facts = MeetingsPresentation.MenuFacts(
      phase: .recording(meetingID: UUID(), startedAt: started), callSound: .captured)
    spy.meetingMenuFacts = facts
    var state = fixture(pipelineState: .idle)
    state.meetingItems = MeetingsPresentation.menuItems(facts, now: started.addingTimeInterval(5))
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: state)
    let before = menu.items.map(\.title)
    controller.refreshMeetingLines(in: menu, now: started.addingTimeInterval(65))
    #expect(item(menu, id: MenuBarItemID.meetingElapsed)?.title == "Recording for 1:05")
    let changed = zip(before, menu.items.map(\.title)).filter { $0 != $1 }
    #expect(changed.count == 1)
  }

  @Test("a tick never puts another meeting's work above the Show item of the first")
  func meetingLinesStayPaired() {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let first = UUID()
    let second = UUID()
    func facts(_ id: UUID, _ fraction: Double) -> MeetingsPresentation.MenuFacts {
      .init(
        phase: .idle,
        processing: .init(meetingID: id, stage: .transcribing(track: .microphone, fraction: fraction)))
    }
    var state = fixture(pipelineState: .idle)
    state.meetingItems = MeetingsPresentation.menuItems(facts(first, 0.2), now: Date())
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: state)

    spy.meetingMenuFacts = facts(first, 0.3)
    controller.refreshMeetingLines(in: menu)
    #expect(item(menu, id: MenuBarItemID.meetingProcessing)?.title == "Writing the transcript (30%)")

    // The first pass ends and another starts while the menu stays open.
    spy.meetingMenuFacts = facts(second, 0.9)
    controller.refreshMeetingLines(in: menu)
    #expect(item(menu, id: MenuBarItemID.meetingProcessing)?.title == "Writing the transcript (30%)")
    perform(item(menu, id: MenuBarItemID.meetingShowInHistory))
    #expect(spy.shownMeetings == [first], "the line and the click are about the same meeting")
  }

  @Test("a click reads the meeting's phase again: Start, Stop, or nothing while it settles")
  func meetingItemActsOnTheCurrentPhase() async {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    var state = fixture(pipelineState: .idle)
    state.meetingItems = MeetingsPresentation.menuItems(.init(phase: .idle), now: Date())
    let menu = NSMenu()
    controller.renderMenu(into: menu, state: state)
    let meeting = item(menu, id: MenuBarItemID.meeting)

    spy.meetingPhase = .idle
    perform(meeting)
    await Task.yield()
    await Task.yield()
    #expect(spy.fired == ["requestMeetingStart"])

    // The menu still says Start, but a meeting began meanwhile: the click stops it.
    spy.meetingPhase = .recording(meetingID: UUID(), startedAt: Date())
    perform(meeting)
    await Task.yield()
    await Task.yield()
    #expect(spy.fired == ["requestMeetingStart", "stopMeeting"])

    spy.meetingPhase = .stopping(meetingID: UUID())
    perform(meeting)
    spy.meetingPhase = nil
    perform(meeting)
    await Task.yield()
    #expect(spy.fired == ["requestMeetingStart", "stopMeeting"])
  }

  @Test("a meeting recording shows the rainbow wave below every dictation state and warning")
  func meetingIconPriority() {
    func icon(_ state: MenuBarViewState) -> MenuBarIconAnimator.IconState {
      MenuBarController.iconState(state)
    }
    var resting = fixture(pipelineState: .idle, updateAvailable: true)
    resting.meetingCapturing = true
    #expect(icon(resting) == .meeting, "a meeting beats the update cue")
    resting.meetingCapturing = false
    #expect(icon(resting) == .updatePending)

    var warned = fixture(pipelineState: .idle, showAccessibilityWarning: true)
    warned.meetingCapturing = true
    #expect(icon(warned) == .error)

    var processing = fixture(pipelineState: .transcribing)
    processing.meetingCapturing = true
    #expect(icon(processing) == .processing, "a running dictation keeps its own icon")

    var dictating = fixture(pipelineState: .recording)
    dictating.meetingCapturing = true
    #expect(icon(dictating) == .recording, "a dictation keeps its own icon")
  }

  @Test("the meeting wave loops, moves right, changes pixels, and stands still under Reduce Motion")
  func meetingWave() throws {
    typealias Animator = MenuBarIconAnimator

    for column in 0..<9 {
      let samples = (0..<40).map {
        Animator.meetingWaveIntensity(column: column, phase: Double($0) / 40)
      }
      #expect(samples.allSatisfy { $0 >= 0 && $0 <= 1 })
      #expect(try #require(samples.min()) < 0.001, "every bar goes back to grey")
      #expect(try #require(samples.max()) > 0.99, "every bar reaches its full colour")

      for phase in [0.0, 0.17, 0.63] {
        #expect(
          abs(
            Animator.meetingWaveIntensity(column: column, phase: phase)
              - Animator.meetingWaveIntensity(column: column, phase: phase + 1)) < 0.000001,
          "one sweep loops")
      }

      // The peak sits at column/9 - 0.25; one ninth of a sweep later it is one column to the
      // right (column 8 wraps to column 0) and this column has dimmed.
      let peakPhase = Double(column) / 9 - 0.25
      #expect(abs(Animator.meetingWaveIntensity(column: column, phase: peakPhase) - 1) < 0.000001)
      #expect(
        abs(
          Animator.meetingWaveIntensity(column: (column + 1) % 9, phase: peakPhase + 1.0 / 9)
            - 1) < 0.000001)
      #expect(Animator.meetingWaveIntensity(column: column, phase: peakPhase + 1.0 / 9) < 0.8)
    }

    func pixels(_ image: NSImage) throws -> [UInt8] {
      let rep = try #require(
        NSBitmapImageRep(
          bitmapDataPlanes: nil, pixelsWide: 88, pixelsHigh: 88, bitsPerSample: 8,
          samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
          bytesPerRow: 88 * 4, bitsPerPixel: 32))
      let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
      let data = try #require(rep.bitmapData)
      let length = rep.bytesPerRow * rep.pixelsHigh
      data.initialize(repeating: 0, count: length)
      NSGraphicsContext.saveGraphicsState()
      defer { NSGraphicsContext.restoreGraphicsState() }
      NSGraphicsContext.current = context
      image.draw(
        in: NSRect(x: 0, y: 0, width: 88, height: 88), from: .zero, operation: .copy,
        fraction: 1)
      context.flushGraphics()
      return Array(UnsafeBufferPointer(start: data, count: length))
    }

    let moving = Animator.meetingWaveFrame(phase: 0, reduceMotion: false)
    #expect(moving.size == NSSize(width: 22, height: 22))
    #expect(moving.isTemplate == false, "a coloured image, not a template")
    let first = try pixels(moving)
    #expect(first.contains { $0 != 0 }, "the frame draws something")
    #expect(
      first == (try pixels(Animator.meetingWaveFrame(phase: 0, reduceMotion: false))),
      "the same phase paints the same pixels")
    #expect(
      first != (try pixels(Animator.meetingWaveFrame(phase: 0.25, reduceMotion: false))),
      "a later phase paints different pixels")

    let still = Animator.meetingWaveFrame(phase: 0, reduceMotion: true)
    #expect(still.isTemplate == false)
    #expect(still.size == NSSize(width: 22, height: 22))
    let stillPixels = try pixels(still)
    #expect(
      stillPixels == (try pixels(Animator.meetingWaveFrame(phase: 0.73, reduceMotion: true))),
      "Reduce Motion ignores the phase")
    #expect(
      stillPixels
        == (try pixels(Animator.renderMeetingWave(intensities: Array(repeating: 0.5, count: 9)))),
      "Reduce Motion shows every bar half coloured")

    #expect(MenuBarController.iconAccessibilityValue(.meeting) == "Recording a meeting")
    #expect(MenuBarController.iconAccessibilityValue(.idle) == nil)
  }

  // MARK: - Update-pending bitmap & pacing (#5031)

  @Test(
    "updatePending renders pre-rendered 1x and 2x bitmap reps with zero custom drawing handlers",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/5031",
      "Update-pending menu bar icon avoids NSCustomImageRep drawing closures")
  )
  func updatePendingUsesPrerenderedBitmaps() throws {
    let animator = MenuBarIconAnimator()
    let button = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
    animator.configure(button: button)
    animator.transition(to: .updatePending)
    defer { animator.transition(to: .idle) }

    let image = try #require(button.image)
    #expect(image.size == NSSize(width: 22, height: 22))
    #expect(image.isTemplate == false)
    let customReps = image.representations.filter { $0 is NSCustomImageRep }
    #expect(customReps.isEmpty, "updatePending must not use lazy NSCustomImageRep drawing blocks")
    let bitmapSizes = Set(
      image.representations.compactMap { $0 as? NSBitmapImageRep }.map {
        "\($0.pixelsWide)x\($0.pixelsHigh)"
      })
    #expect(bitmapSizes == ["22x22", "44x44"])
  }

  @Test(
    "updatePending runs Option B sweep (13 callbacks) + rest (1 callback), reuses cached frames, and cancels on teardown",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/5031",
      "Option B sweep/rest pacing, frame reuse, and timer teardown")
  )
  func updatePendingOptionBCadenceAndTeardown() throws {
    let scheduler = FakeAnimationScheduler()
    let button = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
    do {
      let animator = MenuBarIconAnimator(
        workspaceNotificationCenter: NotificationCenter(),
        distributedNotificationCenter: NotificationCenter(),
        shouldReduceMotion: { false },
        isDisplayAsleepProvider: { false },
        isScreenLockedProvider: { false },
        timerScheduler: scheduler.schedule
      )
      animator.configure(button: button)
      animator.transition(to: .updatePending)

      let firstFrame = try #require(button.image)
      let sweepTimer = try #require(scheduler.activeHandle)
      #expect(sweepTimer.interval == 0.1)
      #expect(sweepTimer.tolerance == 0.02)
      #expect(sweepTimer.repeats == true)

      // 12 callbacks show frames 1…12; 13th enters rest and arms one 2.7s one-shot timer.
      for _ in 0..<12 { sweepTimer.fire() }
      let lastSweepFrame = try #require(button.image)
      #expect(sweepTimer.invalidated == false)
      sweepTimer.fire()
      #expect(sweepTimer.invalidated == true)
      let restImage = try #require(button.image)
      #expect(restImage !== firstFrame)
      #expect(
        restImage === lastSweepFrame,
        "baseline-identical final sweep frame reuses restImage so entering rest skips redundant setImage:")

      let restTimer = try #require(scheduler.activeHandle)
      #expect(restTimer.interval == 2.7)
      #expect(restTimer.tolerance == 0.3)
      #expect(restTimer.repeats == false)

      // Rest-end callback restarts sweep and reuses the exact cached frame-0 NSImage instance.
      restTimer.fire()
      #expect(button.image === firstFrame)
      let secondSweep = try #require(scheduler.activeHandle)
      // Enter rest again, then verify leaving scope (isolated deinit) cancels the rest timer.
      for _ in 0..<13 { secondSweep.fire() }
      #expect(scheduler.activeHandle?.repeats == false)
    }
    #expect(scheduler.activeHandle == nil, "isolated deinit must invalidate active rest timer")
  }

  @Test(
    "updatePending pauses across lock/sleep/wake/unlock and Reduce Motion wins even while locked",
    .bug(
      "https://github.com/saurabhav88/EnviousWispr/issues/5031",
      "Independent system sleep, display sleep, screen lock, and Reduce Motion precedence")
  )
  func updatePendingVisibilityAndReduceMotionStateMachine() throws {
    let workspace = NotificationCenter()
    let distributed = NotificationCenter()
    let scheduler = FakeAnimationScheduler()
    var reduceMotion = false
    var displayAsleepSnapshot: Bool? = false
    let button = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
    let animator = MenuBarIconAnimator(
      workspaceNotificationCenter: workspace,
      distributedNotificationCenter: distributed,
      shouldReduceMotion: { reduceMotion },
      isDisplayAsleepProvider: { displayAsleepSnapshot },
      isScreenLockedProvider: { false },
      timerScheduler: scheduler.schedule
    )
    animator.configure(button: button)

    // Visibility changes before entering `.updatePending` are recorded and hold it paused on entry.
    distributed.post(name: MenuBarIconAnimator.screenLockedNotification, object: nil)
    animator.transition(to: .updatePending)
    #expect(scheduler.activeHandle == nil)
    let restStill = try #require(button.image)

    // Reduce Motion takes precedence over lock (0.6 still vs 0.32 still), zero timers both ways.
    reduceMotion = true
    workspace.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    let reduceMotionStill = try #require(button.image)
    #expect(reduceMotionStill !== restStill)
    #expect(scheduler.activeHandle == nil)
    reduceMotion = false
    workspace.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    #expect(button.image === restStill)
    #expect(scheduler.activeHandle == nil)

    // Lock -> display sleep -> system sleep -> system wake (display still asleep) -> display wake
    // (still locked) -> unlock: stays paused until final unlock.
    workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
    displayAsleepSnapshot = true
    workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
    #expect(scheduler.activeHandle == nil)
    displayAsleepSnapshot = false
    workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    #expect(scheduler.activeHandle == nil, "display wake must not clear screen lock")
    distributed.post(name: MenuBarIconAnimator.screenUnlockedNotification, object: nil)
    let resumedTimer = try #require(scheduler.activeHandle)

    // Unrelated accessibility notification while Reduce Motion is unchanged must not restart sweep.
    workspace.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    #expect(scheduler.activeHandle === resumedTimer)

    // Timer sees Reduce Motion turn on before notification, then Reduce Motion flips back off
    // before the delayed notification arrives: timer parks on 0.6 still, notification resumes sweep.
    reduceMotion = true
    resumedTimer.fire()
    #expect(scheduler.activeHandle == nil)
    #expect(button.image === reduceMotionStill)
    reduceMotion = false
    workspace.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    #expect(scheduler.activeHandle != nil)

    // Unlocked: display sleep -> system sleep -> system wake with unknown (nil) display snapshot
    // retains display-asleep and stays paused until screensDidWake.
    workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
    #expect(scheduler.activeHandle == nil)
    displayAsleepSnapshot = nil
    workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
    #expect(scheduler.activeHandle == nil, "unknown snapshot on didWake retains sleeping display")
    workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    #expect(scheduler.activeHandle != nil)

    // Leaving `.updatePending` while paused must not restart `.updatePending` on wake.
    workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    animator.transition(to: .idle)
    workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    #expect(scheduler.activeHandle == nil)
    #expect(animator.currentState == .idle)
  }

  @Test(
    "processing and meeting stop ticking while locked or asleep and resume on wake",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5172", "Pause timed frames"))
  func timedStatesPauseWhileHidden() throws {
    let workspace = NotificationCenter()
    let distributed = NotificationCenter()
    let scheduler = FakeAnimationScheduler()
    var displayAsleep: Bool? = false
    let button = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
    let animator = MenuBarIconAnimator(
      workspaceNotificationCenter: workspace, distributedNotificationCenter: distributed,
      shouldReduceMotion: { false }, isDisplayAsleepProvider: { displayAsleep },
      isScreenLockedProvider: { false }, timerScheduler: scheduler.schedule)
    animator.configure(button: button)
    animator.transition(to: .processing)
    let wheel = try #require(scheduler.activeHandle)
    wheel.fire()
    let held = try #require(button.image)
    distributed.post(name: MenuBarIconAnimator.screenLockedNotification, object: nil)
    #expect(wheel.invalidated && scheduler.activeHandle == nil && button.image === held)
    distributed.post(name: MenuBarIconAnimator.screenUnlockedNotification, object: nil)
    #expect(try #require(scheduler.activeHandle).invalidated == false && button.image === held)

    // Entering the meeting while the display sleeps shows its frame and arms nothing.
    workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    animator.transition(to: .meeting)
    #expect(scheduler.activeHandle == nil && button.image != nil)
    workspace.post(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
    #expect(scheduler.activeHandle == nil, "a Reduce Motion restart while asleep stays paused")
    workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)

    // A running meeting stops on sleep, ignores its stale callback, stays paused while the
    // display is still asleep after wake, then continues from the frame it showed.
    let wave = try #require(scheduler.activeHandle)
    for _ in 0..<3 { wave.fire() }
    let shown = try #require(button.image)
    workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
    workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
    #expect(wave.invalidated && scheduler.activeHandle == nil)
    wave.handler()
    #expect(button.image === shown, "a stale callback draws nothing")
    displayAsleep = true
    workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
    #expect(scheduler.activeHandle == nil, "waking with the display still asleep stays paused")
    displayAsleep = false
    workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
    #expect(button.image === shown)
    try #require(scheduler.activeHandle).fire()
    _ = try expectLegacyPixels(
      try #require(button.image), MenuBarIconAnimator.meetingWaveFrame(phase: 4.0 / 40, reduceMotion: false))
  }

  @Test(
    "timed frames reuse cached legacy images that draw identically; meeting caches to tick 216,000",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/5172", "Cached timed frames"))
  func timedFramesReuseCachedLegacyImages() throws {
    let scheduler = FakeAnimationScheduler()
    let workspace = NotificationCenter()
    var reduceMotion = true
    let button = NSStatusBarButton(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
    let animator = MenuBarIconAnimator(
      workspaceNotificationCenter: workspace, distributedNotificationCenter: NotificationCenter(),
      shouldReduceMotion: { reduceMotion }, isDisplayAsleepProvider: { false },
      isScreenLockedProvider: { false }, timerScheduler: scheduler.schedule)
    animator.configure(button: button)
    animator.transition(to: .processing)
    var timer = try #require(scheduler.activeHandle)
    #expect(timer.interval == 1.0 / 15.0 && timer.tolerance == 0)
    var cycle: [NSImage] = []
    for tick in 1...240 {
      timer.fire()
      let legacy = MenuBarIconAnimator.renderProcessingWheel(angle: Double(tick % 120) * 3)
      cycle.append(try expectLegacyPixels(try #require(button.image), legacy))
    }
    var misses = zip(cycle.prefix(120), cycle.suffix(120)).filter { $0 !== $1 }.count
    animator.transition(to: .meeting)
    #expect(scheduler.activeHandle == nil, "Reduce Motion shows a still with zero callbacks")
    reduceMotion = false
    let wave = { MenuBarIconAnimator.meetingWaveFrame(phase: $0, reduceMotion: false) }
    for pass in 0..<2 {
      workspace.post(.init(name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification))
      _ = try expectLegacyPixels(try #require(button.image), wave(0))
      timer.handler()
      timer = try #require(scheduler.activeHandle)
      #expect(timer.interval == 1.0 / 20.0 && timer.tolerance == 0 && !timer.invalidated)
      var phase = 0.0
      for tick in 1...216_001 {
        timer.fire()
        phase += 1.0 / 40.0
        if phase >= 1.0 { phase -= 1.0 }
        if pass == 0 && tick <= 40 {
          cycle.append(try expectLegacyPixels(try #require(button.image), wave(phase)))
        }
        misses += tick > 216_000 || button.image === cycle[240 + (tick - 1) % 40] ? 0 : 1
      }
      let fallback = try expectLegacyPixels(try #require(button.image), wave(phase))
      #expect(!cycle.contains { $0 === fallback }, "tick 216,001 is fresh at a fresh phase")
    }
    #expect(misses == 0, "every warm wheel tick and certified meeting tick reuses its slot")
    autoreleasepool { animator.configure(button: NSStatusBarButton()) }
    animator.transition(to: .processing)
    try #require(scheduler.activeHandle).fire()
    #expect(scheduler.activeHandle == nil, "a callback whose button is gone stops its own timer")
  }

  private func expectLegacyPixels(_ image: NSImage, _ legacy: NSImage) throws -> NSImage {
    for name in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
      let space = try #require(CGColorSpace(name: name))
      for side in [22, 44] {
        let bytes = try [legacy, image].map { drawn in
          let ctx = try #require(
            CGContext(
              data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
              space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
          ctx.scaleBy(x: CGFloat(side) / 22, y: CGFloat(side) / 22)
          NSGraphicsContext.saveGraphicsState()
          NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
          drawn.draw(in: NSRect(x: 0, y: 0, width: 22, height: 22))
          NSGraphicsContext.restoreGraphicsState()
          return Array(UnsafeRawBufferPointer(start: ctx.data, count: side * side * 4))
        }
        #expect(bytes[0].contains { $0 != 0 } && bytes[0] == bytes[1], "\(side) px \(name)")
      }
    }
    return image
  }

  @Test("accessibility-warning item dispatches openPermissions")
  func warningItemDispatchesPermissions() {
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let menu = NSMenu()
    controller.renderMenu(
      into: menu, state: fixture(pipelineState: .idle, showAccessibilityWarning: true))
    perform(item(menu, id: MenuBarItemID.accessibilityWarning))
    #expect(spy.fired == ["openPermissions"])
  }

  @Test("microphone-warning item dispatches openPermissions")
  func microphoneWarningItemDispatchesPermissions() {
    // #2549
    let spy = ActionSpy()
    let controller = makeController(spy: spy)
    let menu = NSMenu()
    controller.renderMenu(
      into: menu, state: fixture(pipelineState: .idle, showMicrophoneWarning: true))
    perform(item(menu, id: MenuBarItemID.microphoneWarning))
    #expect(spy.fired == ["openPermissions"])
  }

  @Test("every actionable item carries its stable identifier, and the titles keep their English")
  func identifiersAndEnglishTitles() {
    let controller = makeController(spy: ActionSpy())
    let menu = NSMenu()
    controller.renderMenu(
      into: menu,
      state: fixture(
        pipelineState: .idle, onboardingComplete: false, showAccessibilityWarning: true,
        showMicrophoneWarning: true))
    let expected: [(NSUserInterfaceItemIdentifier, String)] = [
      (MenuBarItemID.continueSetup, "Setup Required: Continue Setup…"),
      (MenuBarItemID.record, "Start Recording"),
      (MenuBarItemID.transcribeFile, "Transcribe a File..."),
      (MenuBarItemID.accessibilityWarning, "Paste disabled — Accessibility required"),
      (MenuBarItemID.microphoneWarning, "Dictation disabled — Microphone access required"),
      (MenuBarItemID.microphone, "Microphone"),
      (MenuBarItemID.openApp, "Open \(AppConstants.appName)"),
      (MenuBarItemID.helpCenter, "Help Center"),
      (MenuBarItemID.appearance, "Appearance"),
      (MenuBarItemID.quit, "Quit \(AppConstants.appName)"),
    ]
    for (id, title) in expected {
      #expect(item(menu, id: id)?.title == title, "\(id.rawValue)")
    }
    #expect(
      item(menu, id: MenuBarItemID.pasteLast)?.title.hasPrefix("Paste Last Dictation") == true)
    #expect(item(menu, id: MenuBarItemID.quickAdd)?.title.hasPrefix("Add to Dictionary") == true)
    let appearance = item(menu, id: MenuBarItemID.appearance)?.submenu?.items.map(\.title)
    #expect(appearance == ["System", "Light", "Dark"])
  }

  // MARK: - Fixtures

  private func fixture(
    pipelineState: PipelineState,
    onboardingComplete: Bool = true,
    vadAutoStop: Bool = false,
    showAccessibilityWarning: Bool = false,
    showMicrophoneWarning: Bool = false,
    hasUpdater: Bool = false,
    updateAvailable: Bool = false,
    updateDisplayVersion: String? = nil,
    installEnabled: Bool = false,
    appearancePreference: AppearancePreference = .system,
    quickAdd: QuickAddMenuState = .nothingSelected,
    quickAddShortcut: String? = "\u{2303}\u{2325} W",
    quickAddContext: SelectionReader.AcquisitionContext = .init(
      pid: 501, bundleIdentifier: "com.apple.TextEdit", focusedSubrole: nil),
    quickAddFallbackEnabled: Bool = true,
    polishSetupWarning: PolishSetupWarningSubjects? = nil,
    polishDownload: PolishDownloadLine? = nil,
    microphoneChoices: [MicrophoneMenuChoice] = [],
    microphoneSelection: String = ""
  ) -> MenuBarViewState {
    var state = MenuBarViewState(
      quickAddShortcut: quickAddShortcut,
      quickAddContext: quickAddContext,
      quickAddFallbackEnabled: quickAddFallbackEnabled,
      quickAdd: quickAdd,
      pipelineState: pipelineState,
      asrLabel: "Parakeet v3",
      llmLabel: "LLM Deactivated",
      onboardingComplete: onboardingComplete,
      vadAutoStop: vadAutoStop,
      vadSilenceTimeout: 2.0,
      showAccessibilityWarning: showAccessibilityWarning,
      showMicrophoneWarning: showMicrophoneWarning,
      hasUpdater: hasUpdater,
      updateAvailable: updateAvailable,
      updateDisplayVersion: updateDisplayVersion,
      installEnabled: installEnabled,
      appearancePreference: appearancePreference
    )
    state.polishSetupWarning = polishSetupWarning
    state.polishDownload = polishDownload
    state.microphoneChoices = microphoneChoices
    state.microphoneSelection = microphoneSelection
    return state
  }

  /// #4021: microphone choices go through a real `MicrophoneChoiceOwner` on an isolated lane whose
  /// click-time read returns `connected`; `settled` reports each choice the owner settles.
  @MainActor
  final class MicrophoneChoiceRig {
    let owner: MicrophoneChoiceOwner
    private let stream = AsyncStream<(String, Bool)>.makeStream()

    init(connected: Set<String>) {
      owner = MicrophoneChoiceOwner(
        lane: CoreAudioQueryLane(label: "test.menu.choice"), connectedUIDs: { Array(connected) })
      let continuation = stream.continuation
      owner.onSettled = { uid, saved in continuation.yield((uid, saved)) }
    }

    /// The next settled choice, or nil when the owner never settles one (fails instead of hanging).
    func nextSettled() async -> (String, Bool)? {
      let continuation = stream.continuation
      // deadline-fallback: a choice the owner never settles fails the test instead of hanging it.
      DispatchQueue.global().asyncAfter(deadline: .now() + 10) { continuation.yield(("<expired>", false)) }
      for await value in stream.stream {
        return value.0 == "<expired>" ? nil : value
      }
      return nil
    }
  }

  private func makeController(
    spy: ActionSpy = ActionSpy(), settings: SettingsManager = SettingsManager(),
    microphoneChoices: MicrophoneChoiceRig = MicrophoneChoiceRig(connected: [])
  ) -> MenuBarController {
    let asrManager = ASRManager(
      engineMutationScope: .alwaysAllowedForTesting, parakeetSelection: ParakeetSelectionProvider())
    // Shared lightweight audio fake from DictationRuntimeTestSupport (same
    // test target). MenuBarController never reads `audioLevel` in these tests
    // (the icon animator's level closure is only wired by `installStatusItem`,
    // which the unit tests do not call).
    let audioCapture: any AudioCaptureInterface = RouterTestAudioCapture()
    let tempDir = TestTemporaryDirectory.url
      .appendingPathComponent("menu-bar-controller-tests-\(UUID().uuidString)")
    let store = TranscriptStore(directory: tempDir)
    let parakeet = DictationRuntimeFixtures.makeParakeetDriver(
      audioCapture: audioCapture, asrManager: asrManager, store: store)
    let whisperDriver = DictationRuntimeFixtures.makeWhisperPipeline(
      audioCapture: audioCapture, store: store)
    let liveRecordingState = LiveRecordingState(
      drivers: DictationDriverRoster(parakeet: parakeet, whisper: whisperDriver),
      audioCapture: audioCapture, asrManager: asrManager)
    let backendMetadata = BackendMetadata(
      settings: settings,
      llmDiscovery: LLMModelDiscoveryCoordinator(keychainManager: KeychainManager(), discoverModels: { _, _ in [] }), cloudModelList: { nil },
      activeModelLoaded: { [weak asrManager] in asrManager?.isModelLoaded ?? false },
      parakeetModelLabel: { "Parakeet v3" })
    // Nil-fake updater factory — no real Sparkle boot in the test process.
    let sparkle = SparkleUpdateController(
      holder: UpdateCoordinatorHolder(),
      updateDialogPresenter: RecordingUpdateDialogPresenter(),
      bundleVersionProvider: { "v-test" },
      updaterFactory: SparkleUpdaterFactory { _, _ in nil })
    let controller = MenuBarController(
      liveRecordingState: liveRecordingState,
      backendMetadata: backendMetadata,
      sparkleUpdateController: sparkle,
      settings: settings,
      permissions: PermissionsService(flagStore: TestDefaults.permissionFlags()),
      actions: MenuBarActions(
        // Rendered per CASE rather than through a description, so a refusal reaching the panel is
        // visible in the assertion instead of collapsing into the same string as an empty read.
        addSelectedWord: { result, context in
          switch result {
          case .text(let t): spy.fired.append("addSelectedWord:\(t)")
          case .noSelection: spy.fired.append("addSelectedWord:<none>")
          case .refused(let why): spy.fired.append("addSelectedWord:refused:\(why.rawValue)")
          }
          // #2465: the click path may post a Copy chord, and it must go to the process the
          // render-time read sampled. Recorded so a context lost on the way through is visible here
          // rather than as a chord landing on the wrong application at runtime.
          spy.fired.append("addSelectedWord:pid:\(context.pid.map(String.init) ?? "none")")
        },
        continueOnboarding: { spy.fired.append("continueOnboarding") },
        openMainWindow: { spy.fired.append("openMainWindow") },
        openHelpCenter: { spy.fired.append("openHelpCenter") },
        microphoneChoices: {
          spy.microphoneChoiceReads += 1
          return []
        },
        chooseMicrophone: { uid in
          microphoneChoices.owner.choose(uid: uid) { settings.chooseInputDevice(uid: $0) }
        },
        openTranscribeFile: { spy.fired.append("openTranscribeFile") },
        openPermissions: { spy.fired.append("openPermissions") },
        polishSetupWarning: { spy.polishSetupWarning },
        openAIPolish: {
          spy.fired.append("openAIPolish")
          spy.openedAIPolishFor.append($0)
        },
        toggleRecording: {
          spy.fired.append("toggleRecording")
          spy.onToggleRecording?()
        },
        meetingPhase: { spy.meetingPhase },
        requestMeetingStart: { spy.fired.append("requestMeetingStart") },
        stopMeeting: { spy.fired.append("stopMeeting") },
        meetingMenuFacts: {
          spy.meetingFactReads += 1
          return spy.meetingMenuFacts
        },
        showMeeting: { spy.shownMeetings.append($0) },
        quit: { spy.fired.append("quit") },
        lastDictation: {
          spy.lastDictationReads += 1
          return spy.lastDictation
        },
        pasteLastDictation: { rowID, target in
          spy.fired.append(
            "pasteLastDictation:\(rowID?.uuidString ?? "none"):"
              + "\(target.map { String($0.processIdentifier) } ?? "none")")
        },
        polishDownload: { spy.polishDownload },
        openAIPolishForDownload: { spy.fired.append("openAIPolishForDownload") },
        resumePolishDownload: { spy.resumed.append($0) },
        performRecoveryDiscard: { spy.recoveryDiscards.append($0) },
        overlayCard: { nil },
        performOverlayCardAction: { id, action in
          spy.fired.append("overlayCard:\(id.rawValue.uuidString):\(action)")
        },
        fileNotice: { spy.fileNotice },
        openFileNotice: { spy.fired.append("openFileNotice") }
      )
    )
    return controller
  }

  private func item(_ menu: NSMenu, _ title: String) -> NSMenuItem? {
    menu.items.first { $0.title == title }
  }

  /// Find by identity, for tests that ACT on an item (#3142: titles are translatable). Title
  /// lookups stay where a test checks what the item says.
  private func item(_ menu: NSMenu, id: NSUserInterfaceItemIdentifier) -> NSMenuItem? {
    menu.items.first { $0.identifier == id }
  }

  private func perform(_ menuItem: NSMenuItem?) {
    guard let menuItem, let action = menuItem.action,
      let target = menuItem.target as? NSObject
    else {
      Issue.record("Menu item missing target/action")
      return
    }
    target.perform(action, with: menuItem)
  }
}

@Suite("Quick Add's menu-bar door (#2412)", .tags(.productOutcome))
@MainActor
struct QuickAddMenuItemTests {
  /// **The title quotes the word, so the user sees WHICH one before spending a click.** The panel
  /// can still correct it; the menu should not be a guess.
  @Test("A readable selection is named in the title, and the item can be chosen")
  func aSelectionIsNamedAndEnabled() {
    let item = MenuBarController.quickAddItem(.ready("clawwed"), fallbackEnabled: true)
    #expect(item.title == "Add \u{201C}clawwed\u{201D}")
    #expect(item.enabled)
  }

  /// **This row asserted the OPPOSITE until #2465, and the reason it flipped is the whole issue.**
  /// "Nothing selected" used to be a fact, so the item was inert and clicking it would have spent a
  /// click on news the menu already had. It is no longer a fact: WhatsApp answers exactly that with
  /// a word visibly highlighted, and the only way to find out is the click.
  ///
  /// So the state is now read as "we do not know", and the row is OFFERED — but only when the
  /// clipboard fallback could actually run, because with it off the menu really does know.
  @Test("An empty read is OFFERED when the fallback can run, and inert when it cannot")
  func nothingSelectedFollowsTheFallback() {
    let offered = MenuBarController.quickAddItem(.nothingSelected, fallbackEnabled: true)
    #expect(offered.title == "Add to Dictionary")
    #expect(offered.enabled, "the menu cannot know, so the click is what finds out")

    let inert = MenuBarController.quickAddItem(.nothingSelected, fallbackEnabled: false)
    #expect(inert.title == "Add to Dictionary")
    #expect(!inert.enabled, "with no fallback to run, an empty read IS the answer")
  }

  /// **Whitespace stays inert either way, and that is the pair the row above needs.** A `.ready`
  /// carrying only spaces is a selection we DID read and that turned out to be nothing, which no
  /// clipboard can improve on. Without this, "offered when the fallback can run" would be
  /// indistinguishable from "always offered".
  @Test("A whitespace-only selection is inert whatever the fallback setting says")
  func whitespaceIsAlwaysInert() {
    for blank in ["", "   ", "\n\t "] {
      for fallback in [true, false] {
        let item = MenuBarController.quickAddItem(.ready(blank), fallbackEnabled: fallback)
        #expect(item.title == "Add to Dictionary", "for \(blank.debugDescription)")
        #expect(!item.enabled, "for \(blank.debugDescription), fallback \(fallback)")
      }
    }
  }

  /// Whitespace around a real word is trimmed rather than quoted — a selection dragged past a word
  /// boundary is the ordinary case, not an edge one.
  @Test("Surrounding whitespace does not reach the title")
  func whitespaceIsTrimmed() {
    #expect(
      MenuBarController.quickAddItem(.ready("  clawwed \n"), fallbackEnabled: true).title
        == "Add \u{201C}clawwed\u{201D}")
  }

  /// **A selection spanning two lines carries a newline, and a newline in a native menu title
  /// renders as a malformed multi-line row.** Collapsed for DISPLAY only — the original still
  /// reaches the panel, so what gets added is what was selected rather than what fitted in a menu.
  @Test("Internal line breaks and tabs are collapsed for display")
  func internalWhitespaceIsCollapsed() {
    #expect(
      MenuBarController.quickAddItem(.ready("clawwed\nmachine"), fallbackEnabled: true).title
        == "Add \u{201C}clawwed machine\u{201D}")
    #expect(
      MenuBarController.quickAddItem(.ready("one\ttwo   three"), fallbackEnabled: true).title
        == "Add \u{201C}one two three\u{201D}")
  }

  /// **A refused read is NOT an empty selection, and collapsing them hid a missing permission.**
  /// With Accessibility off the user HAS selected something and we could not read it; a greyed row
  /// tells them nothing. Enabled, so the panel opens and states the reason.
  @Test("A refused read stays clickable so the panel can say why")
  func aRefusedReadIsNotAnEmptySelection() {
    let blocked = MenuBarController.quickAddItem(
      .blocked(.accessibilityNotTrusted), fallbackEnabled: true)
    #expect(blocked.enabled, "the door that must be reliable cannot fail silently")
    #expect(blocked.title == "Add to Dictionary")

    // **Every refusal renders the SAME row, and the state still carries which one it was.** The
    // display is deliberately uniform — the panel states the reason, not the menu — but dropping the
    // reason here is what forced the click path to re-read without the menu's cap (PR #2427).
    for why in SelectionReader.Refusal.allCases where why != .accessibilityNotTrusted {
      #expect(
        MenuBarController.quickAddItem(.blocked(why), fallbackEnabled: true) == blocked,
        "one row for every refusal")
      #expect(
        QuickAddMenuState.blocked(why).selectionResult == .refused(why),
        "and the panel is handed the refusal we measured, not a fresh guess")
    }
    #expect(QuickAddMenuState.nothingSelected.selectionResult == .noSelection)
    #expect(QuickAddMenuState.ready("clawwed").selectionResult == .text("clawwed"))

    // **Compared with the fallback OFF (#2465).** With it on, an empty read is offered too, so the
    // two states would be indistinguishable here and the row would assert nothing. Off is the
    // configuration in which the original finding still has two sides.
    let empty = MenuBarController.quickAddItem(.nothingSelected, fallbackEnabled: false)
    #expect(!empty.enabled, "and genuinely nothing selected is inert once nothing can be tried")
    #expect(
      blocked.title == empty.title,
      "the titles match; it is the ENABLED state that separates them, which is the whole finding")
  }

  /// **Cutting on scalars can land inside a character.** A family emoji is several scalars and one
  /// glyph; splitting it renders as rubble.
  @Test("Truncation never splits a character")
  func truncationRespectsGraphemes() {
    let families = String(repeating: "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", count: 40)
    let title = MenuBarController.quickAddItem(.ready(families), fallbackEnabled: true).title

    #expect(title.hasSuffix("\u{2026}\u{201D}"))
    // Every character between the quotes is a whole family, never a fragment of one.
    let inner = title.dropFirst(5).dropLast(2)
    #expect(
      inner.allSatisfy { $0 == "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}" },
      "a split grapheme would appear here as a lone person or a stray joiner: \(inner)")
    #expect(
      title.unicodeScalars.count <= MenuBarController.quickAddTitleScalars + 7,
      "and the scalar ceiling still bounds the pathological case")
  }

  /// **The reader admits 512 scalars and a menu is not where 512 characters belong.** This bounds
  /// the TITLE only; the panel still receives and can add the whole selection.
  @Test("A long selection is truncated for display, with an ellipsis")
  func aLongSelectionIsTruncated() {
    let long = String(repeating: "a", count: 200)
    let item = MenuBarController.quickAddItem(.ready(long), fallbackEnabled: true)

    #expect(item.enabled)
    #expect(item.title.hasSuffix("\u{2026}\u{201D}"), "the user is told it was cut")
    #expect(
      item.title.count == MenuBarController.quickAddTitleCharacters + 7,
      "`Add ` is four characters, plus two quotes and the ellipsis")
  }

  /// A selection exactly at the boundary is NOT truncated — the paired case, without which the row
  /// above passes for a truncation that fires one scalar early.
  @Test("A selection exactly at the display limit keeps all of it")
  func theBoundaryIsNotTruncated() {
    let exact = String(repeating: "a", count: MenuBarController.quickAddTitleCharacters)
    let item = MenuBarController.quickAddItem(.ready(exact), fallbackEnabled: true)

    #expect(!item.title.contains("\u{2026}"))
    #expect(item.title == "Add \u{201C}\(exact)\u{201D}")
  }
}

/// Records which `MenuBarActions` closure fired, in order.
@MainActor
final class ActionSpy {
  var onToggleRecording: (() -> Void)?
  var recoveryDiscards: [RecoveryDiscardOffer] = []
  var fired: [String] = []
  /// #3972: what `meetingPhase` reports; nil means EnviousMeet is not there.
  var meetingPhase: MeetingCoordinator.Phase?
  /// #3972 R34: what `meetingMenuFacts` reports, and which meetings Show opened.
  var meetingMenuFacts: MeetingsPresentation.MenuFacts?
  var shownMeetings: [UUID] = []
  /// #3106: what `lastDictation` answers; nil means History has nothing to reuse.
  var lastDictation: (id: UUID, text: String)?
  /// #3438: what `polishSetupWarning` answers, and what each AI Polish open was told.
  var polishSetupWarning: PolishSetupWarningSubjects?
  var openedAIPolishFor: [PolishSetupWarningSubjects] = []
  /// #4845: what `polishDownload` answers, and which models Resume was asked for.
  var polishDownload: PolishDownloadLine?
  var fileNotice: FileImportFinishedCard.Notice?
  var resumed: [LocalPolishModelID] = []
  /// How often the unrelated menu inputs were sampled (the polish tick must leave them alone).
  var lastDictationReads = 0
  var microphoneChoiceReads = 0
  var meetingFactReads = 0
}

/// Deterministic manual timer scheduler for `MenuBarIconAnimator` tests (#5031).
@MainActor
private final class FakeAnimationScheduler {
  @MainActor
  final class Handle: MenuBarAnimationTimerHandle {
    let interval: TimeInterval
    let tolerance: TimeInterval
    let repeats: Bool
    let handler: @MainActor () -> Void
    private(set) var invalidated = false
    private weak var owner: FakeAnimationScheduler?

    init(
      interval: TimeInterval, tolerance: TimeInterval, repeats: Bool,
      owner: FakeAnimationScheduler, handler: @escaping @MainActor () -> Void
    ) {
      self.interval = interval
      self.tolerance = tolerance
      self.repeats = repeats
      self.owner = owner
      self.handler = handler
    }

    func fire() {
      guard !invalidated else { return }
      if !repeats {
        invalidated = true
        if owner?.activeHandle === self { owner?.activeHandle = nil }
      }
      handler()
    }

    func invalidate() {
      invalidated = true
      if owner?.activeHandle === self { owner?.activeHandle = nil }
    }
  }

  private(set) var activeHandle: Handle?

  func schedule(
    interval: TimeInterval, tolerance: TimeInterval, repeats: Bool,
    handler: @escaping @MainActor () -> Void
  ) -> any MenuBarAnimationTimerHandle {
    let handle = Handle(
      interval: interval, tolerance: tolerance, repeats: repeats, owner: self, handler: handler)
    activeHandle = handle
    return handle
  }
}
