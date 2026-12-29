import AppKit
import EnviousWisprCore
import EnviousWisprLocalPolish
import EnviousWisprServices
import Foundation
import SwiftUI

/// PR-B.3 of #763 — App-owned home for the menu bar surface: the
/// `NSStatusItem`, the dropdown menu, the animated icon, the `NSMenuDelegate`
/// conformance, and the five menu actions. Extracted from `AppDelegate` so the
/// AppKit adapter shrinks toward its ≤120-line target.
///
/// Strong owner is `EnviousWisprApp` as `@State`; `AppDelegate` holds a weak
/// ref pushed via `attach(...)`. Not environment-injected — no SwiftUI view
/// consumes the menu surface.
///
/// Menu rendering and icon mapping are PURE functions over a `MenuBarViewState`
/// value (`renderMenu(into:state:)`, `iconState(_:)`). The impure
/// `currentViewState()` reads the live homes; the split makes the menu surface
/// deterministically golden-testable (`LiveRecordingState` / `PermissionsService`
/// are `final` with `private(set)` state and cannot be posed in a unit test).
@MainActor
final class MenuBarController: NSObject {
  /// Private collaborator — moved from `AppDelegate` unchanged.
  private let iconAnimator = MenuBarIconAnimator()

  /// Narrow read dependencies — all PR11-survivors, injected at construction.
  /// This home reads display facts only through these refs — never through the
  /// frozen god-object the epic is deleting.
  private let liveRecordingState: LiveRecordingState
  private let backendMetadata: BackendMetadata
  private let sparkleUpdateController: SparkleUpdateController
  private let settings: SettingsManager
  private let permissions: PermissionsService

  /// Menu action callbacks, packaged into one `Sendable` struct.
  private let actions: MenuBarActions

  /// The status item. `var` Optional — created in `installStatusItem()`.
  /// #4012: where the menu bar icon is on screen, for the call panel under it.
  var statusItemFrame: NSRect? { statusItem?.button?.window?.frame }

  private var statusItem: NSStatusItem?
  /// #3972 R34: ticks the meeting block's time and percent while the menu is open.
  private var meetingTicker: Timer?

  init(
    liveRecordingState: LiveRecordingState,
    backendMetadata: BackendMetadata,
    sparkleUpdateController: SparkleUpdateController,
    settings: SettingsManager,
    permissions: PermissionsService,
    actions: MenuBarActions
  ) {
    self.liveRecordingState = liveRecordingState
    self.backendMetadata = backendMetadata
    self.sparkleUpdateController = sparkleUpdateController
    self.settings = settings
    self.permissions = permissions
    self.actions = actions
  }

  // MARK: - Status item lifecycle

  /// Create the status item, configure the icon animator, build the menu, and
  /// install the accessibility-change icon-refresh seam. Called once from
  /// `AppDelegate.applicationDidFinishLaunching` (was `setupStatusItem()`).
  func installStatusItem() {
    // #2480: start toward the right end on a Mac that has never placed ours (seeded by
    // `MenuBarStatusItem`). #4849: the item was created at the start of launch so it keeps
    // `Item-0`, ahead of the hidden SwiftUI menu bar scene.
    statusItem = MenuBarStatusItem.take()
    guard let button = statusItem?.button else { return }

    iconAnimator.configure(button: button)

    let menu = Self.makeStatusMenu(delegate: self)
    statusItem?.menu = menu
    renderMenu(into: menu, state: currentViewState())

    // PR-B.3 of #763: the accessibility-change icon-refresh trigger moves here
    // from `AppDelegate.applicationDidFinishLaunching`. `AppDelegate.swift:228`
    // was the sole assigner of this single-slot closure — a verified 1:1
    // transfer. The owner of the icon owns the trigger.
    permissions.onPermissionChange = { [weak self] in self?.updateIcon() }

    // #1019: flip the icon to / from the "update waiting" gold-wave cue the
    // moment availability changes, even with no window or menu open. The
    // coordinator exists by now (startUpdater() ran in
    // applicationWillFinishLaunching, before this didFinishLaunching call).
    sparkleUpdateController.updateCoordinator?.onAvailabilityChange = { [weak self] in
      self?.updateIcon()
    }
    observeMeetingPhase()
    updateIcon()
  }

  /// #3972: the icon follows a meeting starting, recording and stopping, with no window or
  /// menu open. `meetingPhase` reads `MeetingCoordinator.phase`, which is observable; the
  /// tracking is one-shot, so each change re-arms it.
  private func observeMeetingPhase() {
    withObservationTracking {
      _ = actions.meetingPhase()
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        self.updateIcon()
        self.observeMeetingPhase()
      }
    }
  }

  // MARK: - Icon

  /// Update the status item icon for the current pipeline / permission state.
  func updateIcon() {
    let state = currentViewState()
    let icon = Self.iconState(state)
    iconAnimator.transition(to: icon)
    statusItem?.button?.setAccessibilityValue(Self.iconAccessibilityValue(icon))
  }

  /// What VoiceOver adds to the icon for a cue drawn without words. #1019: the gold-wave cue
  /// (#3441: only while the cue is on); #3972 R34: the meeting wave (#4116).
  static func iconAccessibilityValue(_ icon: MenuBarIconAnimator.IconState) -> String? {
    switch icon {
    case .updatePending:
      return String(
        localized: "Update available",
        comment: "Menu bar menu, VoiceOver: the menu bar icon when an update is waiting.")
    case .meeting:
      return String(
        localized: "Recording a meeting",
        comment: "Menu bar, VoiceOver: the menu bar icon while EnviousMeet records a meeting.")
    case .idle, .recording, .processing, .error:
      return nil
    }
  }

  /// Pure icon-state mapping, ported from the pre-PR-B.3
  /// `AppDelegate.updateIcon()`; #3883 widened warning eligibility from `.idle`
  /// to every resting state.
  static func iconState(_ state: MenuBarViewState) -> MenuBarIconAnimator.IconState {
    // #2549: the microphone warning forces the same error icon state as
    // Accessibility's, since either one means dictation is currently broken.
    // #3883: every resting state (`!isActive`) is eligible, not only `.idle`.
    // A finished dictation rests in `.complete` until the next session starts,
    // so an `.idle`-only check hid a revoke made after any successful take.
    // Active states still win, so a running take keeps its own icon.
    let isResting = !state.pipelineState.isActive
    let needsAccessWarning =
      isResting
      && (state.showAccessibilityWarning || state.showMicrophoneWarning)
    let onboardingIncomplete = !state.onboardingComplete

    if needsAccessWarning || (onboardingIncomplete && isResting) {
      return .error
    } else if case .error = state.pipelineState {
      return .error
    } else if state.pipelineState == .recording {
      return .recording
    } else if state.pipelineState == .transcribing || state.pipelineState == .polishing
      || state.pipelineState == .loadingModel
    {
      return .processing
    } else if state.meetingCapturing {
      // #3972 R47: a meeting recording shows the rainbow wave (#4116), below every dictation
      // state and warning, and above the update cue.
      return .meeting
    } else {
      // #1019: idle-with-update variant. Chosen ONLY here, after onboarding /
      // warning / error / recording / processing — so the update cue never
      // overrides a higher-priority state.
      // #3441: the cue is the user's to turn off; the menu item and What's New still say it.
      return state.updateAvailable && state.showUpdateAlert ? .updatePending : .idle
    }
  }

  /// Build the status-item menu with auto-enabling OFF.
  ///
  /// **Without that, every `isEnabled = false` in `renderMenu` is silently ignored.** `NSMenu`
  /// auto-enables by default: an item with a valid target and action is enabled whatever the
  /// property says, unless the target implements `validateMenuItem`. Nothing here did.
  ///
  /// Found by Live UAT on #2412 — the Quick Add item rendered ENABLED with no selection, which is
  /// the one thing it must never be, while its unit test correctly reported the DECISION as false.
  /// Decision tested, wiring not.
  ///
  /// **It was never only the new item.** `recordItem.isEnabled = !(state.pipelineState.isActive &&
  /// !isRecording)` has been inert for as long as it has existed, so Start Recording stayed
  /// clickable mid-transcription. Turning auto-enabling off makes every one of those assignments
  /// mean what it says.
  ///
  /// A factory rather than two lines inside `installStatusItem`, so the property is assertable
  /// without a test seam, a stored property, or a way to tear the status item back down.
  static func makeStatusMenu(delegate: NSMenuDelegate) -> NSMenu {
    let menu = NSMenu()
    menu.autoenablesItems = false
    menu.delegate = delegate
    return menu
  }

  // MARK: - Menu rendering

  /// What the Quick Add item says, and whether it can be chosen.
  ///
  /// **Disabled with a generic title when there is nothing to add, rather than enabled onto a
  /// refusal.** An item that opens a panel only to say "nothing selected" spends a click to deliver
  /// news the menu already had — and this cluster has produced three separate defects where a
  /// sentence was composed from a neighbouring value rather than from what actually happened.
  ///
  /// Truncated for display. `SelectionReader` admits up to 512 scalars, and a menu item is not where
  /// 512 characters belong; the panel shows the whole thing.
  ///
  /// **`fallbackEnabled` has no default, and the row it governs changed meaning in #2465.** A read
  /// that returns "nothing selected" used to be a fact: the user had highlighted nothing, so the
  /// row was inert and clicking it would have spent a click on news the menu already had. It is no
  /// longer a fact. WhatsApp answers exactly that with a word visibly highlighted, and terminals do
  /// a related thing, so the honest state at render time is "we do not know" — and the way to find
  /// out costs a clipboard, which is what the click is for.
  ///
  /// So the row is OFFERED when the clipboard fallback could run, and stays inert when it could
  /// not, because with the fallback off the menu really does know.
  static func quickAddItem(
    _ state: QuickAddMenuState,
    fallbackEnabled: Bool
  ) -> (title: String, enabled: Bool) {
    switch state {
    case .nothingSelected:
      return (Self.addToDictionaryTitle, fallbackEnabled)
    case .blocked:
      // **Enabled, and that is the point.** A refused read is not an empty selection: the user has
      // selected something and we could not read it, usually because Accessibility is off. A greyed
      // row tells them nothing, so this one opens the panel, which exists to state the reason. The
      // door that is meant to be the reliable one must not fail silently. One refusal gets more
      // than a reason: `noFocusedElement` is re-read downstream, bounded and from the same app only,
      // because Electron apps hide their focus while this menu is open (#3986).
      return (Self.addToDictionaryTitle, true)
    case .ready(let selection):
      // **A `.ready` carrying only whitespace is the empty case wearing the wrong label.** The
      // reader trims, so this is not a state it can produce — but the type permits it, and a row
      // reading `Add “”` that opens a panel on nothing is worse than an inert one.
      guard !selection.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return (Self.addToDictionaryTitle, false)
      }
      return (Self.readyTitle(selection), true)
    }
  }

  /// The title for a readable selection.
  ///
  /// **Display only.** `representedObject` still carries the ORIGINAL selection, so what gets added
  /// is what the user selected rather than what fitted in a menu — the same separation this cluster
  /// has had to relearn three times, where a sentence was composed from a neighbouring value
  /// instead of from what the write path was given.
  ///
  /// Trimming, whitespace collapsing and truncation moved to `HeardWordDisplay` (#2476), which the
  /// panel header now shares. Two renderers of one value had two answers, and only this one bounded
  /// it; the algorithm is unchanged, so this row's existing assertions still pin it.
  private static func readyTitle(_ selection: String) -> String {
    let shown = HeardWordDisplay.bounded(
      selection, characters: Self.quickAddTitleCharacters, scalars: Self.quickAddTitleScalars)
    return String(
      localized: "menu.quickAdd.addSelection", defaultValue: "Add \u{201C}\(shown)\u{201D}",
      comment:
        "Menu bar menu: adds the selected word to Your Words. %@ is the selected text; use this language's quotation marks."
    )
  }

  static var pasteLastTitle: String {
    String(
      localized: "Paste Last Dictation",
      comment: "Menu bar menu: pastes the last dictation into the app in front.")
  }

  static var addToDictionaryTitle: String {
    String(
      localized: "Add to Dictionary",
      comment: "Menu bar menu: adds the word selected in any app to Your Words.")
  }

  /// The Quick Add chord as READABLE TEXT, or nil when there is nothing sensible to show.
  ///
  /// **Text, never a key equivalent, and two review rounds went into learning why.** A global hotkey
  /// is a PHYSICAL key code registered with the system; a menu key equivalent is a CHARACTER matched
  /// against the active keyboard layout. They coincide on ANSI and diverge on AZERTY or Dvorak — so
  /// an item carrying a key equivalent can respond to a different physical key than the shortcut it
  /// claims to advertise. That is not cosmetic, and it is unique to key equivalents.
  ///
  /// Formatted by `KeySymbols.format`, which is what `HotkeyRecorderView` and
  /// onboarding already use for this same binding, so the menu says exactly what Settings says. Any
  /// residual inaccuracy on an exotic layout is the app-wide one and belongs where that formatter
  /// lives — fixing it HERE alone would make the menu disagree with the Keybinds screen, which is
  /// worse than being consistently approximate.
  ///
  /// **Silent unless Quick Add would actually ANSWER the chord, and that question is ASKED rather
  /// than re-derived.** Three review rounds found three different ways a configured binding can
  /// belong to someone else — the same binding as Record or Cancel; a binding differing only in a
  /// modifier Carbon discards; and a bare modifier the record chord reserves. Each fix was correct
  /// and each exposed the next, which is the signature of describing a set instead of enumerating
  /// one.
  ///
  /// The set is closed by the app's two dispatch paths, and one authority,
  /// `ShortcutMatcher.ownsItsBinding`, answers for both with the reasoning attached (#3106: five
  /// roles, most severe first, and a higher role always wins):
  ///
  /// - a BARE MODIFIER is dispatched by `ShortcutMatcher.role(forBareModifierKeyCode:)`, which
  ///   encodes record-wins-a-tie, cancel-outranks-Quick-Add-while-armed, and the refusal when a
  ///   higher role's chord needs that modifier;
  /// - a CHORD is dispatched by Carbon and is refused when a higher role holds the same chord on the
  ///   modifiers Carbon actually registers, or a higher role's bare modifier intercepts it.
  ///
  /// `isBareModifier` decides which, so there is no third case to miss.
  ///
  /// **Omitted rather than resolved to the effective owner:** there is no honest short hint for
  /// "this chord belongs to Start Recording", and the row itself still works. This menu exists
  /// BECAUSE the shortcut can fail, so advertising a chord that starts or cancels a recording is
  /// the one lie this surface must not tell.
  ///
  /// #3106: asked for any role, so the Paste Last Dictation item follows the same rule.
  static func shortcutLabel(for role: ShortcutRole, bindings: ShortcutBindings) -> String? {
    guard ShortcutMatcher.ownsItsBinding(role, in: bindings) else { return nil }
    guard case .keyboard(let keyCode, let modifiers) = bindings[role] else { return nil }

    // `nameForKeyCode` falls back to `Key <n>` for anything it does not know, which teaches nothing
    // and looks like a bug. Say nothing instead. Decided on the typed lookup, not on that text
    // (#3142). A modifier-only chord never takes the fallback.
    let isModifierOnly = ModifierKeyCodes.isModifierOnly(keyCode) && modifiers.isEmpty
    guard isModifierOnly || KeySymbols.knownName(for: keyCode) != nil else { return nil }
    let formatted = KeySymbols.format(keyCode: keyCode, modifiers: modifiers)
    guard !formatted.isEmpty else { return nil }
    return formatted
  }

  /// The rendered title: what the item does, then the chord that does it faster.
  ///
  /// Two spaces rather than one, which is the convention AppKit itself uses when a menu title
  /// carries its own trailing hint — a single space reads as part of the sentence.
  static func quickAddTitle(base: String, shortcut: String?) -> String {
    guard let shortcut, !shortcut.isEmpty else { return base }
    return "\(base)  \(shortcut)"
  }

  /// How much of the selection the title shows. Not a limit on what can be ADDED — the reader's
  /// ceiling is that — only on what fits a menu without pushing the rest of it off screen.
  ///
  /// TWO limits, because they bound different things. Characters are what the user counts;
  /// scalars bound the pathological case where a handful of characters carry hundreds of scalars.
  /// How long the menu will wait for the frontmost application to answer EACH Accessibility
  /// operation.
  ///
  /// **Per operation, and the read makes two on the path that renders a word** — the focused-element
  /// lookup and the selected-text read — so the worst case there is 0.5s total, which is the bound
  /// the menu was always meant to hold to. An earlier version set 0.5 here and claimed 0.5 total,
  /// which was wrong by a factor of two.
  ///
  /// **A THIRD operation since #2465, and only where nothing was found.** `readForAcquisition` also
  /// reads the focused element's subrole, on the handle it already holds and already bounded, on
  /// exactly the outcomes the clipboard fallback can act on. So a menu opening onto a readable
  /// selection is unchanged at 0.5s, and one opening onto an app that publishes nothing can reach
  /// 0.75s. That is stated rather than hidden because it is the case this timeout exists to bound,
  /// and it is the case that just got slower.
  ///
  /// Longer than any healthy Accessibility read, shorter than a user tolerates a menu not opening.
  static let quickAddReadTimeout: Float = 0.25

  /// **One answer, aliased rather than repeated.** The panel header bounds the same heard word for
  /// the same reason, and two constants carrying 24 in two files is the shape that agrees today and
  /// drifts silently later. A site that genuinely wants a different bound passes one — `bounded`
  /// takes both limits — rather than declaring a second copy of this one.
  static let quickAddTitleCharacters = HeardWordDisplay.characters
  static let quickAddTitleScalars = HeardWordDisplay.scalars

  /// Pure menu builder. Fills `menu` from `state`. Logic byte-identical to the
  /// pre-PR-B.3 `AppDelegate.populateMenu(_:)`. Internal (not private) so
  /// `MenuBarControllerTests` can drive it with `MenuBarViewState` fixtures.
  func renderMenu(into menu: NSMenu, state: MenuBarViewState) {
    menu.removeAllItems()

    // Onboarding abort item — shown at the very top when setup is incomplete.
    if !state.onboardingComplete {
      let setupItem = NSMenuItem(
        title: String(
          localized: "menu.setupRequired.continue",
          defaultValue: "Setup Required: Continue Setup…"
        ),
        action: #selector(continueOnboardingAction),
        keyEquivalent: ""
      )
      setupItem.image = NSImage(
        systemSymbolName: "exclamationmark.circle.fill",
        accessibilityDescription: String(
          localized: "Setup required",
          comment: "Menu bar menu, VoiceOver: the icon beside Continue Setup."))
      setupItem.target = self
      setupItem.identifier = MenuBarItemID.continueSetup
      menu.addItem(setupItem)
      menu.addItem(.separator())
    }

    // #5047: the persistent overlay card on screen, repeated here so a keyboard-only or VoiceOver
    // user can answer it; the pill window can never take the keyboard. Header, the card's own
    // choices, separator. Each choice carries the presentation it was sampled from, and the
    // director refuses it if that card is no longer the one on screen.
    if let card = state.overlayCard {
      menu.addItem(NSMenuItem.sectionHeader(title: card.title))
      for choice in card.choices {
        let item = NSMenuItem(
          title: choice.title, action: #selector(overlayCardChoiceAction(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = OverlayCardChoiceBox(
          presentation: card.presentation, action: choice.action)
        item.identifier = MenuBarItemID.overlayCardChoice
        menu.addItem(item)
      }
      menu.addItem(.separator())
    }

    // #5741: when a meeting is active (starting, recording, stopping, or processing), promote
    // its block above model info, version, Open EnviousWispr, and dictation controls, right below
    // setupRequired and overlayCard. While recording, a separator sits between the status lines
    // and Stop Meeting Recording so users never stop the recording trying to open it.
    let promoteMeeting = MeetingsPresentation.shouldPromoteMenuItems(state.meetingItems)
    if promoteMeeting {
      let hasShowLive = state.meetingItems.contains { $0.kind == .showLive }
      for meeting in state.meetingItems {
        if hasShowLive && meeting.kind == .control {
          menu.addItem(.separator())
        }
        menu.addItem(meetingMenuItem(meeting))
      }
      menu.addItem(.separator())
    }

    // #1019: prominent "update waiting" item near the top. Disabled (with a
    // "finish dictating" hint) while dictation is active; the coordinator's
    // install path is guarded too, so this is defense-in-depth, not the sole
    // gate.
    if state.updateAvailable {
      let installTitle: String = {
        guard state.installEnabled else {
          return String(
            localized: "Update ready: finish dictating to install",
            comment: "Menu bar menu: an update waits until dictation ends.")
        }
        if let v = state.updateDisplayVersion, !v.isEmpty {
          return String(
            localized: "Update ready: Install v\(v)",
            comment:
              "Menu bar menu: installs the waiting update. %@ is the version number, such as 2.6.0."
          )
        }
        return String(
          localized: "Update ready: Install", comment: "Menu bar menu: installs the waiting update."
        )
      }()
      let updateItem = NSMenuItem(
        title: installTitle, action: #selector(installUpdateAction), keyEquivalent: "")
      updateItem.image = NSImage(
        systemSymbolName: "arrow.down.circle.fill",
        accessibilityDescription: String(
          localized: "Install update",
          comment: "Menu bar menu, VoiceOver: the icon beside the update item."))
      updateItem.target = self
      updateItem.isEnabled = state.installEnabled
      updateItem.identifier = MenuBarItemID.installUpdate
      menu.addItem(updateItem)
      menu.addItem(.separator())
    }

    // Status: ASR model — LLM model
    let statusTitle = "\(state.asrLabel) — \(state.llmLabel)"
    let statusLineItem = NSMenuItem(title: statusTitle, action: nil, keyEquivalent: "")
    statusLineItem.isEnabled = false
    menu.addItem(statusLineItem)

    // Version
    let versionItem = NSMenuItem(
      title: String(
        localized: "Version: \(AppConstants.appVersion)",
        comment: "Menu bar menu: the app version. %@ is the version number."),
      action: nil, keyEquivalent: "")
    versionItem.isEnabled = false
    menu.addItem(versionItem)

    menu.addItem(.separator())

    // #3454: first, in its own group (founder 2026-10-04): opens the app's window on History, its
    // first page (was "Settings...", which opened Dictation > Engine). No key equivalent: Cmd+, means Settings, and it only ever worked while
    // this menu was open.
    let openAppItem = NSMenuItem(
      title: String(
        localized: "Open \(AppConstants.appName)",
        comment: "Menu bar menu: opens the app's main window on History. %@ is the app name, EnviousWispr."),
      action: #selector(openMainWindowAction),
      keyEquivalent: "")
    openAppItem.image = NSImage(
      systemSymbolName: "macwindow",
      accessibilityDescription: String(
        localized: "menu.openApp.icon", defaultValue: "Window",
        comment: "Menu bar menu, VoiceOver: the icon beside Open EnviousWispr."))
    openAppItem.target = self
    openAppItem.identifier = MenuBarItemID.openApp
    menu.addItem(openAppItem)

    menu.addItem(.separator())

    // Record / Stop
    let isRecording = state.pipelineState == .recording
    let recordTitle =
      isRecording
      ? String(
        localized: "Stop Recording", comment: "Menu bar menu: stops the dictation in progress.")
      : String(localized: "Start Recording", comment: "Menu bar menu: starts a dictation.")
    let recordSymbol = isRecording ? "stop.circle" : "mic.fill"
    let recordDescription =
      isRecording
      ? String(
        localized: "Stop", comment: "Menu bar menu, VoiceOver: the icon beside Stop Recording.")
      : String(
        localized: "Record", comment: "Menu bar menu, VoiceOver: the icon beside Start Recording.")
    let recordItem = NSMenuItem(
      title: recordTitle, action: #selector(toggleRecordingAction), keyEquivalent: "")
    recordItem.image = NSImage(
      systemSymbolName: recordSymbol, accessibilityDescription: recordDescription)
    recordItem.target = self
    recordItem.identifier = MenuBarItemID.record
    recordItem.isEnabled = !(state.pipelineState.isActive && !isRecording)
    menu.addItem(recordItem)

    // Transcribe a File (#2772): the founder asked for it in the first UAT round of the
    // import wizard. Opens the unified window on that page; the page itself does the rest.
    // Directly under Start Recording: the two ways to get words in share a group (founder
    // 2026-10-04, #3454; before that it followed the shortcut rows, #2811).
    let transcribeFileItem = NSMenuItem(
      title: String(
        localized: "Transcribe a File...", comment: "Menu bar menu: opens Transcribe a File."),
      action: #selector(openTranscribeFileAction), keyEquivalent: "")
    transcribeFileItem.image = NSImage(
      systemSymbolName: "doc.badge.plus",
      accessibilityDescription: String(
        localized: "Transcribe a File",
        comment: "Menu bar menu, VoiceOver: the icon beside Transcribe a File."))
    transcribeFileItem.target = self
    transcribeFileItem.identifier = MenuBarItemID.transcribeFile
    menu.addItem(transcribeFileItem)

    // #5613: the card under the icon cannot be reached from the keyboard, so its Open is here too.
    if let notice = actions.fileNotice() {
      let noticeItem = NSMenuItem(
        title: String(localized: FileImportFinishedCard.title(notice.end)),
        action: #selector(openFileNoticeAction), keyEquivalent: "")
      noticeItem.image = NSImage(
        systemSymbolName: notice.end == .ready ? "checkmark.circle" : "exclamationmark.triangle",
        accessibilityDescription: nil)
      noticeItem.target = self
      noticeItem.identifier = MenuBarItemID.fileNotice
      menu.addItem(noticeItem)
    }

    // #3972 R34: while idle, the meeting Start item stays after Transcribe a File. Active blocks
    // are promoted near the top above (#5741).
    if !promoteMeeting {
      for meeting in state.meetingItems {
        menu.addItem(meetingMenuItem(meeting))
      }
    }

    // Auto-stop on silence indicator
    if state.vadAutoStop {
      let autoStopTitle =
        isRecording
        ? String(
          localized:
            "Auto-stop: Active (\(String(format: "%.1fs", locale: .current, state.vadSilenceTimeout)) silence)",
          comment:
            "Menu bar menu: auto-stop is watching this recording. %@ is the silence length, such as 1.5s."
        )
        : String(
          localized: "Auto-stop on silence: On",
          comment: "Menu bar menu: auto-stop on silence is switched on.")
      let autoStopItem = NSMenuItem(title: autoStopTitle, action: nil, keyEquivalent: "")
      autoStopItem.image = NSImage(
        systemSymbolName: "waveform.badge.minus",
        accessibilityDescription: String(
          localized: "Auto-stop on silence",
          comment: "Menu bar menu, VoiceOver: the icon beside the auto-stop line."))
      autoStopItem.isEnabled = false
      menu.addItem(autoStopItem)
    }

    if let offer = state.recoveryDiscard {
      let label = DictationNarrator.discardRecoveringRecordingLabel
      let item = NSMenuItem(
        title: label, action: #selector(discardRecoveringRecording(_:)), keyEquivalent: "")
      item.attributedTitle = NSAttributedString(
        string: label, attributes: [.foregroundColor: NSColor(Color.stError)])
      item.keyEquivalentModifierMask = []
      item.image = NSImage(systemSymbolName: "trash", accessibilityDescription: nil)
      item.target = self
      item.representedObject = offer
      item.identifier = MenuBarItemID.recoveryDiscard
      menu.addItem(item)
    }

    menu.addItem(.separator())

    // Quick Add (#2412) and Paste Last Dictation: the two shortcut helpers, their own group under
    // the ways to get words in (founder 2026-10-04, #3454). Neither is configuration.
    let quickAdd = Self.quickAddItem(
      state.quickAdd, fallbackEnabled: state.quickAddFallbackEnabled)
    // **No key equivalent, deliberately** — see `shortcutLabel`. The chord rides in the
    // title as text, so the menu teaches the fast path without registering a second way to fire it.
    let quickAddItem = NSMenuItem(
      title: Self.quickAddTitle(base: quickAdd.title, shortcut: state.quickAddShortcut),
      action: #selector(addSelectedWordAction), keyEquivalent: "")
    // **Cleared explicitly, because AppKit does not default it to empty.** A fresh `NSMenuItem`
    // carries `.command` in its mask whatever its key equivalent is — measured, 1048576 — so leaving
    // it means the item is one future `keyEquivalent` assignment away from silently claiming a ⌘
    // chord nobody chose. Found by a test asserting the item carries no chord at all.
    quickAddItem.keyEquivalentModifierMask = []
    quickAddItem.image = NSImage(
      systemSymbolName: "text.badge.plus",
      accessibilityDescription: String(
        localized: "Add to dictionary",
        comment: "Menu bar menu, VoiceOver: the icon beside Add to Dictionary."))
    quickAddItem.target = self
    quickAddItem.identifier = MenuBarItemID.quickAdd
    quickAddItem.isEnabled = quickAdd.enabled
    // **The selection rides on the ITEM, which is AppKit's own place for it.** A field on the
    // controller would be one value shared by every render, and could drift from the title sitting
    // beside it; this cannot, because they are set together and thrown away together. It also keeps
    // this class off its stored-property ceiling, which refused the field and was right to.
    // **EVERY row carries its own outcome, not just a ready one.** The previous version attached
    // text to a ready row and nothing to the others, so the click path had to re-read to find out
    // what had happened — without this read's cap, and after the menu had closed, by which time a
    // live read can answer about US rather than about the user's document.
    // **And the CONTEXT rides with it (#2465), from the same sample the read used.** The click path
    // may post a Copy chord, and the process it aims at has to be the one the user was looking at
    // when the menu was drawn — not whatever `NSWorkspace` says now, which after a menu click is us.
    quickAddItem.representedObject = QuickAddMenuSelection(
      result: state.quickAdd.selectionResult, context: state.quickAddContext)
    menu.addItem(quickAddItem)

    // Paste Last Dictation (#3106), directly under Quick Add: the other thing a user does to the
    // app they are in right now. Always present; disabled when nothing may be reused. Its chord
    // rides in the title as text, never as a key equivalent, for the reason `shortcutLabel` gives.
    let pasteLastItem = NSMenuItem(
      title: Self.quickAddTitle(base: Self.pasteLastTitle, shortcut: state.pasteLastShortcut),
      action: #selector(pasteLastDictationAction), keyEquivalent: "")
    pasteLastItem.keyEquivalentModifierMask = []
    pasteLastItem.image = NSImage(
      systemSymbolName: "doc.on.clipboard",
      accessibilityDescription: String(
        localized: "Paste last dictation",
        comment: "Menu bar menu, VoiceOver: the icon beside Paste Last Dictation."))
    pasteLastItem.target = self
    pasteLastItem.identifier = MenuBarItemID.pasteLast
    pasteLastItem.isEnabled = state.lastDictation != nil
    // The row id and the target ride on the ITEM, sampled when the menu opened, for the same
    // reasons Quick Add's selection does. The TEXT does not: the action re-reads the row by id.
    pasteLastItem.representedObject = state.lastDictation
    if let lastDictation = state.lastDictation {
      // VoiceOver may skip the disabled preview row below, so the item itself carries it.
      pasteLastItem.setAccessibilityLabel(
        String(
          localized: "Paste Last Dictation: \(lastDictation.preview)",
          comment:
            "Menu bar menu, VoiceOver: Paste Last Dictation with its text. %@ is the start of the last dictation."
        ))
    }
    menu.addItem(pasteLastItem)
    if let lastDictation = state.lastDictation {
      let preview = NSMenuItem(title: lastDictation.preview, action: nil, keyEquivalent: "")
      preview.isEnabled = false
      preview.indentationLevel = 1
      menu.addItem(preview)
    }

    // Accessibility warning — shown only when paste is unavailable and not dismissed.
    // #4532 W1'': the stuck shortcut uses its own title; #4923 Choose Apps uses the History
    // banner's sentence. Every kind opens Permissions settings.
    if state.showAccessibilityWarning {
      let warningItem = NSMenuItem(
        title: String(localized: Self.accessibilityWarningTitle(state.accessibilityWarningLine)),
        action: #selector(openPermissionsAction),
        keyEquivalent: ""
      )
      warningItem.image = NSImage(
        systemSymbolName: "exclamationmark.shield.fill",
        accessibilityDescription: String(
          localized: "Accessibility required",
          comment: "Menu bar menu, VoiceOver: the icon beside the Accessibility warning."))
      warningItem.target = self
      warningItem.identifier = MenuBarItemID.accessibilityWarning
      menu.addItem(warningItem)
    }

    // #2549: microphone warning — always shown while denied (no dismiss,
    // unlike Accessibility's, since a denied mic means zero dictation output
    // at all rather than a clipboard-only fallback).
    if state.showMicrophoneWarning {
      let micWarningItem = NSMenuItem(
        title: String(
          localized: "Dictation disabled — Microphone access required",
          comment: "Menu bar menu: dictation needs the microphone permission."),
        action: #selector(openPermissionsAction),
        keyEquivalent: ""
      )
      micWarningItem.image = NSImage(
        systemSymbolName: "exclamationmark.shield.fill",
        accessibilityDescription: String(
          localized: "Microphone access required",
          comment: "Menu bar menu, VoiceOver: the icon beside the microphone warning."))
      micWarningItem.target = self
      micWarningItem.identifier = MenuBarItemID.microphoneWarning
      menu.addItem(micWarningItem)
    }

    // #3438: the chosen AI polish model is not set up. A reminder, not an error: dictation still
    // works (basic cleanup only), so the icon does not change and the line has no dismissal.
    // #4721: one line, about AI polish, the EnviousMeet summary engine, or both.
    // #4845 D-F: the selected AI polish model's download takes the slot while it runs or waits
    // paused; the warning returns when it ends.
    if let item = Self.polishSlotItem(
      onboardingComplete: state.onboardingComplete, download: state.polishDownload,
      warning: state.polishSetupWarning, target: self)
    {
      menu.addItem(item)
    }

    let polishSlotEnd = NSMenuItem.separator()
    polishSlotEnd.identifier = MenuBarItemID.polishSlotEnd
    menu.addItem(polishSlotEnd)

    // #3454: Microphone submenu: Auto, then each input in the Settings dropdown's order, checkmark
    // on the saved choice. The same choice as Settings > Dictation > Microphone, saved through the
    // same shared `MicrophoneChoiceOwner` and `SettingsManager.chooseInputDevice(uid:)` (#4021),
    // so the two can never disagree and only the latest choice is saved.
    let microphoneItem = NSMenuItem(
      title: String(
        localized: "Microphone",
        comment: "Menu bar menu: the submenu for choosing the microphone used for recording."),
      action: nil, keyEquivalent: "")
    microphoneItem.image = NSImage(
      systemSymbolName: "mic",
      accessibilityDescription: String(
        localized: "menu.microphone.icon", defaultValue: "Microphone",
        comment: "Menu bar menu, VoiceOver: the icon beside Microphone."))
    let microphoneSubmenu = NSMenu()
    let autoChoice = MicrophoneMenuChoice(uid: "", title: String(localized: "Auto"))
    // A device with no UID is skipped: its key would be "", which is Auto's.
    for choice in [autoChoice] + state.microphoneChoices.filter({ !$0.uid.isEmpty }) {
      let item = NSMenuItem(
        title: choice.title, action: #selector(setMicrophoneAction(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = choice.uid
      item.state = choice.uid == state.microphoneSelection ? .on : .off
      microphoneSubmenu.addItem(item)
    }
    microphoneItem.submenu = microphoneSubmenu
    microphoneItem.identifier = MenuBarItemID.microphone
    menu.addItem(microphoneItem)

    // Appearance submenu (System / Light / Dark) — checkmark on the current
    // preference. Mirrors the Settings → Appearance picker (#1047).
    let appearanceItem = NSMenuItem(
      title: String(
        localized: "Appearance", comment: "Menu bar menu: the submenu for light or dark appearance."
      ), action: nil, keyEquivalent: "")
    appearanceItem.image = NSImage(
      systemSymbolName: "circle.lefthalf.filled",
      accessibilityDescription: String(
        localized: "Appearance", comment: "Menu bar menu, VoiceOver: the icon beside Appearance."))
    let appearanceSubmenu = NSMenu()
    for option in AppearancePreference.allCases {
      let title =
        switch option {
        case .system:
          String(
            localized: "System",
            comment: "Menu bar menu: Appearance submenu: follow the system appearance.")
        case .light:
          String(
            localized: "Light", comment: "Menu bar menu: Appearance submenu: light appearance.")
        case .dark:
          String(localized: "Dark", comment: "Menu bar menu: Appearance submenu: dark appearance.")
        }
      let item = NSMenuItem(
        title: title, action: #selector(setAppearanceAction(_:)), keyEquivalent: "")
      item.target = self
      item.representedObject = option.rawValue
      item.state = option == state.appearancePreference ? .on : .off
      appearanceSubmenu.addItem(item)
    }
    appearanceItem.submenu = appearanceSubmenu
    appearanceItem.identifier = MenuBarItemID.appearance
    menu.addItem(appearanceItem)

    menu.addItem(.separator())

    // #3454: the help website, the app's only general help link.
    let helpItem = NSMenuItem(
      title: String(
        localized: "Help Center", comment: "Menu bar menu: opens the help website in the browser."),
      action: #selector(openHelpCenterAction), keyEquivalent: "")
    helpItem.image = NSImage(
      systemSymbolName: "questionmark.circle",
      accessibilityDescription: String(
        localized: "menu.helpCenter.icon", defaultValue: "Help",
        comment: "Menu bar menu, VoiceOver: the icon beside Help Center."))
    helpItem.target = self
    helpItem.identifier = MenuBarItemID.helpCenter
    menu.addItem(helpItem)

    // Check for Updates — targets SparkleUpdateController so it can tag the
    // install source as "menu" for telemetry attribution (issue #343).
    // PR-B.1 of #763 retargeted target/action to the controller; PR-B.3
    // preserves that wiring verbatim.
    if state.hasUpdater {
      let updateItem = NSMenuItem(
        title: String(
          localized: "Check for Updates…", comment: "Menu bar menu: checks for a new version."),
        action: #selector(SparkleUpdateController.openUpdateCheckFromMenu(_:)),
        keyEquivalent: "")
      updateItem.image = NSImage(
        systemSymbolName: "arrow.triangle.2.circlepath",
        accessibilityDescription: String(
          localized: "menu.checkForUpdates.icon", defaultValue: "Update",
          comment: "Menu bar menu, VoiceOver: the icon beside Check for Updates."))
      updateItem.target = sparkleUpdateController
      updateItem.identifier = MenuBarItemID.checkForUpdates
      menu.addItem(updateItem)
    }

    menu.addItem(.separator())

    // Quit
    let quitItem = NSMenuItem(
      title: String(
        localized: "Quit \(AppConstants.appName)",
        comment: "Menu bar menu: quits the app. %@ is the app name, EnviousWispr."),
      action: #selector(quitAction), keyEquivalent: "q")
    quitItem.image = NSImage(
      systemSymbolName: "power",
      accessibilityDescription: String(
        localized: "Quit", comment: "Menu bar menu, VoiceOver: the icon beside Quit."))
    quitItem.target = self
    quitItem.identifier = MenuBarItemID.quit
    menu.addItem(quitItem)
  }

  /// Snapshot the live homes into a value the pure renderer/mapper consume.
  /// Reads are byte-identical to the pre-PR-B.3 `AppDelegate.populateMenu` /
  /// `updateIcon` reads.
  /// **`quickAdd` is a PARAMETER, not a read taken here, and that is deliberate.** This
  /// builder feeds three paths — the initial menu build, every icon refresh, and the menu-open path —
  /// and only the last is licensed to read the world: opening a status menu leaves the user's own
  /// application frontmost (measured twice, #2412), which is exactly what makes the answer theirs.
  /// An Accessibility round trip on an icon refresh would be work nobody asked for, against a
  /// frontmost app that may well be us.
  ///
  /// **`quickAddContext` is defaulted to an EMPTY sample, never to a live one (#2465).** The two
  /// paths that do not read leave it empty, and an empty context refuses the copy path rather than
  /// posting a chord at a pid nobody sampled. A default that reached out to `NSWorkspace` would be a
  /// second sample waiting for a caller who omits it, which is the shape `SelectionReader` records
  /// cloud review finding on PR #2428.
  ///
  /// **`lastDictationTarget` is defaulted to nil for the same reason (#3106).** Only the menu-open
  /// path samples the frontmost application; a nil target makes a click refuse (`target_gone`)
  /// rather than paste into whatever is in front.
  private func currentViewState(
    quickAdd: QuickAddMenuState = .nothingSelected,
    quickAddContext: SelectionReader.AcquisitionContext = .init(
      pid: nil, bundleIdentifier: nil, focusedSubrole: nil),
    lastDictationTarget: NSRunningApplication? = nil,
    overlayCard: OverlayCardMenu? = nil, recoveryDiscard: RecoveryDiscardOffer? = nil
  ) -> MenuBarViewState {
    // #1019: read the pending-update state (non-critical only — critical routes
    // to Sparkle's own UX) and the active-dictation guard.
    let pending: UpdateAvailabilityService.AvailableUpdate? = {
      if case .available(let u) = sparkleUpdateController.updateCoordinator?.service.state ?? .none,
        !u.isCriticalUpdate
      {
        return u
      }
      return nil
    }()
    // #2197: ask the coordinator whether an install is refused rather than
    // re-deriving the condition here. Recomputing it locally is what produced an
    // ENABLED Install item the guard then silently swallowed, and reading it from
    // the owner also keeps this file free of a Pipeline import it has no business
    // holding — the architecture guard that refused that import was right.
    let installRefused =
      sparkleUpdateController.updateCoordinator?.installRefusedNow ?? false

    // An ineligible Record and translate key is not the current owner of its keys (#5005).
    let activeBindings = settings.shortcutBindings.active(
      recordTranslatedEligible: actions.recordTranslatedEligible())

    return MenuBarViewState(
      quickAddShortcut: Self.shortcutLabel(for: .quickAdd, bindings: activeBindings),
      quickAddContext: quickAddContext,
      quickAddFallbackEnabled: settings.quickAddClipboardFallback,
      quickAdd: quickAdd,
      pipelineState: liveRecordingState.pipelineState,
      asrLabel: backendMetadata.modelLabel,
      llmLabel: backendMetadata.llmLabel,
      onboardingComplete: settings.onboardingState == .completed,
      vadAutoStop: settings.vadAutoStop,
      vadSilenceTimeout: settings.vadSilenceTimeout,
      showAccessibilityWarning: permissions.menuAccessibilityWarning != nil,
      accessibilityWarningLine: Self.accessibilityWarningLine(
        permissions.menuAccessibilityWarning,
        keyIsBareModifier: settings.shortcutBindings.record.isBareModifier),
      showMicrophoneWarning: permissions.cachedMicrophonePermissionIsDenied,
      hasUpdater: sparkleUpdateController.hasUpdater,
      updateAvailable: pending != nil,
      showUpdateAlert: settings.showMenuBarUpdateAlert,
      updateDisplayVersion: pending?.displayVersion,
      installEnabled: pending != nil && !installRefused,
      appearancePreference: settings.appearancePreference,
      pasteLastShortcut: Self.shortcutLabel(for: .pasteLast, bindings: activeBindings),
      polishSetupWarning: actions.polishSetupWarning(),
      polishDownload: actions.polishDownload(),
      lastDictation: actions.lastDictation().map {
        LastDictationMenuState(
          rowID: $0.id, preview: LastDictationMenuState.preview(of: $0.text),
          target: lastDictationTarget)
      },
      microphoneChoices: actions.microphoneChoices(),
      microphoneSelection: settings.preferredInputDeviceIDOverride,
      meetingItems: actions.meetingMenuFacts().map {
        MeetingsPresentation.menuItems($0, now: Date())
      } ?? [],
      meetingCapturing: actions.meetingPhase().map { $0 != .idle } ?? false,
      overlayCard: overlayCard, recoveryDiscard: recoveryDiscard
    )
  }

  // MARK: - Menu actions

  /// **Reads nothing. The selection was captured when the menu was RENDERED**, while the user's own
  /// application was still frontmost; a read now would describe a later moment than the row chosen.
  /// That ordering is the whole reason this door works. One exception, owned downstream: a
  /// `noFocusedElement` refusal is re-read by `SelectionAcquisition`, same app only (#3986).
  @objc private func addSelectedWordAction(_ sender: NSMenuItem) {
    // A row we rendered always carries its outcome AND the sample it came from. The fallback is not
    // a real case — it exists so a menu item built by something other than `renderMenu` cannot
    // silently add an empty word, and the empty context it carries refuses the copy path rather
    // than posting a chord at a pid nobody sampled.
    let carried =
      sender.representedObject as? QuickAddMenuSelection
      ?? QuickAddMenuSelection(
        result: .refused(.noFocusedElement),
        context: SelectionReader.AcquisitionContext(
          pid: nil, bundleIdentifier: nil, focusedSubrole: nil))
    actions.addSelectedWord(carried.result, carried.context)
  }

  /// Hands the row id and target sampled at menu-open to the action, which re-reads the row.
  @objc private func pasteLastDictationAction(_ sender: NSMenuItem) {
    let carried = sender.representedObject as? LastDictationMenuState
    actions.pasteLastDictation(carried?.rowID, carried?.target)
  }

  @objc private func continueOnboardingAction() {
    actions.continueOnboarding()
  }

  @objc private func toggleRecordingAction() {
    Task {
      await actions.toggleRecording()
      updateIcon()
    }
  }

  @objc private func openMainWindowAction() {
    actions.openMainWindow()
  }

  @objc private func openHelpCenterAction() {
    actions.openHelpCenter()
  }

  /// #3454: save the microphone chosen in the Microphone submenu ("" is Auto) through the same
  /// owner Settings uses.
  @objc private func setMicrophoneAction(_ sender: NSMenuItem) {
    guard let uid = sender.representedObject as? String else { return }
    // #3479: a mic unplugged while the menu was open leaves a clickable row. The shared choice
    // owner saves Auto ("") at once and any other UID only if it is still plugged in (checked
    // off the main actor, #4021) and still the latest choice.
    actions.chooseMicrophone(uid)
  }

  @objc private func openTranscribeFileAction() {
    actions.openTranscribeFile()
  }

  @objc private func openFileNoticeAction() {
    actions.openFileNotice()
  }

  /// #3972: Start (through the shared Start flow) or Stop, decided by the phase NOW.
  @objc private func meetingAction() {
    guard let phase = actions.meetingPhase() else { return }
    switch MeetingsPresentation.control(phase).action {
    case .start: Task { await actions.requestMeetingStart() }
    case .stop: Task { await actions.stopMeeting() }
    case .show, .none: return
    }
  }

  /// #3972 R34, #4320, #5741: Open Live Meeting & Notes / Show in History open History on that meeting.
  @objc private func showMeetingAction(_ sender: NSMenuItem) {
    guard let meetingID = sender.representedObject as? UUID else { return }
    actions.showMeeting(meetingID)
  }

  static func meetingItemID(_ kind: MeetingsPresentation.MenuItem.Kind) -> NSUserInterfaceItemIdentifier {
    switch kind {
    case .control: return MenuBarItemID.meeting
    case .elapsed: return MenuBarItemID.meetingElapsed
    case .callSound: return MenuBarItemID.meetingCallSound
    case .showLive: return MenuBarItemID.meetingShowLive
    case .processing: return MenuBarItemID.meetingProcessing
    case .showInHistory: return MenuBarItemID.meetingShowInHistory
    }
  }

  private func meetingMenuItem(_ meeting: MeetingsPresentation.MenuItem) -> NSMenuItem {
    let item = NSMenuItem(title: meeting.title, action: nil, keyEquivalent: "")
    item.identifier = Self.meetingItemID(meeting.kind)
    item.isEnabled = meeting.isEnabled
    switch meeting.action {
    case .start, .stop:
      item.action = #selector(meetingAction)
      item.target = self
    case .show(let meetingID):
      item.action = #selector(showMeetingAction(_:))
      item.target = self
      item.representedObject = meetingID
    case .none:
      // The Start/Stop item keeps its place while it cannot be clicked; status lines sit under it.
      if meeting.kind != .control { item.indentationLevel = 1 }
    }
    if meeting.kind == .control {
      item.image = NSImage(
        systemSymbolName: meeting.action == .stop ? "stop.circle" : "person.2.wave.2",
        accessibilityDescription: String(
          localized: "EnviousMeet",
          comment: "Menu bar menu, VoiceOver: the icon beside the meeting recording item."))
    }
    return item
  }

  /// #3972 R34: while the menu is open, the recording time and the pass's percent move. Only the
  /// titles of items already shown change, and only while they are still about the meeting their
  /// Show item opens; any other change shows at the next open.
  func refreshMeetingLines(in menu: NSMenu, now: Date = Date()) {
    guard let facts = actions.meetingMenuFacts() else { return }
    let fresh = MeetingsPresentation.menuItems(facts, now: now)
    let pairs: [(MeetingsPresentation.MenuItem.Kind, MeetingsPresentation.MenuItem.Kind)] = [
      (.elapsed, .showLive), (.processing, .showInHistory),
    ]
    for (lineKind, showKind) in pairs {
      guard let line = fresh.first(where: { $0.kind == lineKind }),
        case .show(let freshID)? = fresh.first(where: { $0.kind == showKind })?.action,
        let shown = menu.items.first(where: { $0.identifier == Self.meetingItemID(showKind) }),
        shown.representedObject as? UUID == freshID
      else { continue }
      menu.items.first { $0.identifier == Self.meetingItemID(lineKind) }?.title = line.title
    }
  }

  // MARK: #4845 D-F: the AI polish slot

  /// The one AI polish line: the selected model's download (downloading with a known percent,
  /// or paused) after Setup, else the setup warning (#3438, #4721), else nothing. One slot, one
  /// sparkle icon.
  static func polishSlotItem(
    onboardingComplete: Bool, download: PolishDownloadLine?,
    warning: PolishSetupWarningSubjects?, target: AnyObject
  ) -> NSMenuItem? {
    guard onboardingComplete else { return nil }
    if let download {
      let item: NSMenuItem
      switch download {
      case .downloading(_, let fraction):
        let percent = fraction.formatted(.percent.precision(.fractionLength(0)))
        item = NSMenuItem(
          title: String(
            localized: "AI polish downloading · \(percent)",
            comment:
              "Menu bar menu: the AI polish model is downloading. %@ is the percent done, formatted for the region, such as 42%."
          ),
          action: #selector(openAIPolishForDownloadAction), keyEquivalent: "")
      case .paused(let model):
        item = NSMenuItem(
          title: String(
            localized: "AI polish download paused · Resume",
            comment: "Menu bar menu: the AI polish download is paused; clicking resumes it."),
          action: #selector(resumePolishDownloadAction), keyEquivalent: "")
        // The exact model this line was built for; the click resumes only that one.
        item.representedObject = PolishDownloadModelBox(model)
      }
      item.image = NSImage(systemSymbolName: "sparkles", accessibilityDescription: item.title)
      item.target = target
      item.identifier = MenuBarItemID.polishDownload
      return item
    }
    guard let subjects = warning else { return nil }
    let polishItem = NSMenuItem(
      title: PolishSetupSurfaceCopy.menuLine(subjects),
      action: #selector(openAIPolishAction),
      keyEquivalent: "")
    polishItem.image = NSImage(
      systemSymbolName: "sparkles",
      accessibilityDescription: subjects.summary == nil
        ? String(
          localized: "AI polish needs setup",
          comment: "Menu bar menu, VoiceOver: the icon beside the AI polish setup line.")
        // The line's own words, so VoiceOver names the engine the line is about.
        : PolishSetupSurfaceCopy.menuLine(subjects))
    polishItem.target = target
    // What the line was about when the menu was built; the click reports this.
    polishItem.representedObject = subjects
    polishItem.identifier = MenuBarItemID.polishSetup
    return polishItem
  }

  /// What a slot item says and does, for the tick's "unchanged" check.
  private static func slotSignature(_ item: NSMenuItem) -> String {
    let carried: String
    if let box = item.representedObject as? PolishDownloadModelBox {
      carried = String(describing: box.model)
    } else if let subjects = item.representedObject as? PolishSetupWarningSubjects {
      carried = String(describing: subjects)
    } else {
      carried = ""
    }
    return [item.identifier?.rawValue ?? "", item.title, carried].joined(separator: "|")
  }

  /// The open-menu tick: rebuilds the AI polish slot from the three facts it shows (Setup done,
  /// the download, the setup warning), never the whole menu state, in place before its separator
  /// (percent, paused to downloading, the download ending and the warning returning).
  func refreshPolishSlot(in menu: NSMenu) {
    let fresh = Self.polishSlotItem(
      onboardingComplete: settings.onboardingState == .completed,
      download: actions.polishDownload(), warning: actions.polishSetupWarning(), target: self)
    let slotIDs = [MenuBarItemID.polishDownload, MenuBarItemID.polishSetup]
    if let shown = menu.items.firstIndex(where: { item in
      slotIDs.contains { $0 == item.identifier }
    }) {
      if let fresh, Self.slotSignature(fresh) == Self.slotSignature(menu.items[shown]) { return }
      menu.removeItem(at: shown)
      if let fresh { menu.insertItem(fresh, at: shown) }
      return
    }
    guard let fresh,
      let end = menu.items.firstIndex(where: { $0.identifier == MenuBarItemID.polishSlotEnd })
    else { return }
    menu.insertItem(fresh, at: end)
  }

  /// #4845: the downloading line opens AI Polish in Settings (the warning's selector needs its
  /// subjects, which a download line has none of).
  @objc private func openAIPolishForDownloadAction(_ sender: NSMenuItem) {
    actions.openAIPolishForDownload()
  }

  /// #4845: Resume for the exact model the line was built for; the action re-reads the selection
  /// and the paused state before starting anything.
  @objc private func resumePolishDownloadAction(_ sender: NSMenuItem) {
    guard let box = sender.representedObject as? PolishDownloadModelBox else { return }
    actions.resumePolishDownload(box.model)
  }

  /// #3438: the AI polish setup line opens Settings on AI Polish, reporting what the line
  /// showed when the menu was built (even if the setup was finished since). #4721: a line about
  /// the summary engine alone opens the Summaries tab.
  @objc private func openAIPolishAction(_ sender: NSMenuItem) {
    guard let subjects = sender.representedObject as? PolishSetupWarningSubjects else { return }
    actions.openAIPolish(subjects)
  }

  /// #1047: set the window-appearance preference from the Appearance submenu.
  /// The `didSet` persists it and the bootstrapper applies it to `NSApp`.
  @objc private func setAppearanceAction(_ sender: NSMenuItem) {
    guard let raw = sender.representedObject as? String,
      let preference = AppearancePreference(rawValue: raw)
    else { return }
    settings.appearancePreference = preference
  }

  /// The menu's Accessibility warning line, kept apart by kind so a Choose Apps grant is not
  /// shown as a stuck shortcut (#4923).
  enum AccessibilityWarningLine: Equatable {
    case notAllowed, stuck, limited(keyIsBareModifier: Bool)
  }

  static func accessibilityWarningLine(
    _ warning: PermissionsService.AccessibilityWarning?, keyIsBareModifier: Bool
  ) -> AccessibilityWarningLine {
    switch warning {
    case nil, .notAllowed: .notAllowed
    case .stuckWillRestart, .stuckOpensSettings: .stuck
    case .limited: .limited(keyIsBareModifier: keyIsBareModifier)
    }
  }

  static func accessibilityWarningTitle(_ line: AccessibilityWarningLine) -> LocalizedStringResource {
    switch line {
    case .notAllowed:
      LocalizedStringResource(
        "Paste disabled — Accessibility required",
        comment: "Menu bar menu: paste needs the Accessibility permission.")
    case .stuck: AccessibilityWarningCopy.menuStuck
    case .limited(let bare): AccessibilityWarningCopy.limited(keyIsBareModifier: bare)
    }
  }

  @objc private func openPermissionsAction() {
    actions.openPermissions()
  }

  @objc private func quitAction() {
    actions.quit()
  }

  /// #1019: install the waiting update from the menu item. The coordinator
  /// re-checks active dictation before relaunching, so a stale-enabled item
  /// still cannot kill in-flight work.
  @objc private func installUpdateAction() {
    sparkleUpdateController.updateCoordinator?.requestUserUpdateAction(
      source: "menu_update_item",
      mode: .installAvailable
    )
  }

  @objc private func discardRecoveringRecording(_ sender: NSMenuItem) {
    guard let offer = sender.representedObject as? RecoveryDiscardOffer else { return }
    actions.performRecoveryDiscard(offer)
  }

  /// An open menu can outlive the recovery it offered to stop.
  func removeRecoveryDiscard(_ offer: RecoveryDiscardOffer, from menu: NSMenu? = nil) {
    guard let menu = menu ?? statusItem?.menu,
      let item = menu.items.first(where: { $0.identifier == MenuBarItemID.recoveryDiscard }),
      item.representedObject as? RecoveryDiscardOffer == offer else { return }
    menu.removeItem(item)
  }

  /// #5047: a persistent overlay card's choice, answered from the menu.
  @objc private func overlayCardChoiceAction(_ sender: NSMenuItem) {
    guard let box = sender.representedObject as? OverlayCardChoiceBox else { return }
    actions.performOverlayCardAction(box.presentation, box.action)
  }
}

// MARK: - NSMenuDelegate

extension MenuBarController: NSMenuDelegate {
  /// #3972 R34: a one-second tick while the menu is open, in the menu's own tracking mode (the
  /// default mode does not run while a menu tracks).
  nonisolated func menuWillOpen(_ menu: NSMenu) {
    MainActor.assumeIsolated {
      meetingTicker?.invalidate()
      let ticker = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
        MainActor.assumeIsolated {
          guard let self, let open = self.statusItem?.menu else { return }
          self.refreshMeetingLines(in: open)
          self.refreshPolishSlot(in: open)
        }
      }
      RunLoop.main.add(ticker, forMode: .eventTracking)
      meetingTicker = ticker
    }
  }

  nonisolated func menuDidClose(_ menu: NSMenu) {
    MainActor.assumeIsolated {
      meetingTicker?.invalidate()
      meetingTicker = nil
    }
  }

  /// Repopulate menu items each time the menu opens so state is fresh.
  /// `NSMenu` delegate methods are always called on the main thread.
  ///
  /// The `menu` parameter is not captured into the `MainActor` closure (that
  /// would be a Swift 6 `sending` data-race: `menu` is task-isolated). Instead
  /// `statusItem?.menu` — the same object, MainActor-isolated — is re-fetched
  /// inside, exactly as the pre-PR-B.3 `AppDelegate.menuNeedsUpdate` did.
  nonisolated func menuNeedsUpdate(_ menu: NSMenu) {
    MainActor.assumeIsolated {
      if let currentMenu = statusItem?.menu {
        // #3106: the Paste Last target, taken FIRST. The Quick Add read below may take up to 0.5s,
        // and the item must carry the application that was in front when the menu opened. The
        // measurement below is why this is the user's application rather than us.
        let lastDictationTarget = NSWorkspace.shared.frontmostApplication

        // The one read, at the one moment it is about the user's document rather than about us.
        //
        // **MEASURED rather than assumed, and the claim is exactly the measurement.** A standalone
        // AppKit probe — a status item and nothing else — opened its menu with `performClick` on
        // macOS 26.7 (build 25G220) and read `NSWorkspace.frontmostApplication` before, inside `menuNeedsUpdate`,
        // and after: unchanged throughout, `isUs=false` inside the hook. So on that path this read
        // is about another application's document.
        //
        // **What that does NOT establish: a real mouse click, or another macOS version.** Both
        // enter the same tracking loop, which is why the probe is worth having, but neither was
        // observed — so this is evidence, not a general fact about AppKit, and a future `isUs=true`
        // here is a gap in the evidence rather than a contradiction.
        //
        // It matters because #2413 adds a refusal for "we are the frontmost application": if
        // opening this menu DID activate us, the entry would be permanently blocked.
        //
        // **Reproduce it rather than look for the artifact — `docs/` is gitignored
        // (`.gitignore:340`), so no checkout will ever hold that probe.** An earlier version of
        // this comment cited a path there, which is worse than citing nothing: it tells the reader
        // evidence exists and sends them to find it. Cloud review caught it, PR #2427.
        //
        // Thirty lines, no app involved: an `NSApplication` at `.accessory` policy, one
        // `NSStatusItem` whose menu has this delegate, `NSWorkspace.frontmostApplication` recorded
        // before `button.performClick(nil)`, inside `menuNeedsUpdate`, and after. Two traps —
        // `performClick` enters a modal tracking loop where `DispatchQueue.main.async` never runs,
        // so schedule the dismissal with a `Timer` in `.common`; and write findings to a file as
        // they are taken, since `print` to a pipe block-buffers and a hang leaves nothing.
        //
        // **Bounded, because `menuNeedsUpdate` must be synchronous.** A frontmost application whose
        // Accessibility provider stalls would otherwise hold the main actor and the menu would not
        // open at all. The bound is PER OPERATION and the read makes two, so the worst case is
        // 0.5s — longer than any healthy read, shorter than a user tolerates a dead menu.
        //
        // All three outcomes are carried. A refusal is NOT an empty selection — collapsing them is
        // what made a missing Accessibility permission look identical to having selected nothing.
        //
        // **`readForAcquisition` rather than `read` (#2465): it touches no clipboard and posts no
        // key.** Its one write is the target's accessibility wake (`AccessibilityWake`, #3986). It
        // is the same read; it additionally hands back which application answered, taken from the
        // sample the read itself used. The click path needs that and must not take its own: a
        // later sample is a later moment (in the measured cases a status-item click kept the user's
        // app in front, 2026-10-23, #3986). Every read pays the bounded wake operations; on the
        // fallback-eligible outcomes it also costs one more Accessibility operation on a handle
        // already bounded by the timeout above.
        let (readResult, readContext) = SelectionReader.readForAcquisition(
          timeout: Self.quickAddReadTimeout,
          sampleSubrole: settings.quickAddClipboardFallback)
        let quickAdd: QuickAddMenuState = {
          switch readResult {
          case .text(let text): return .ready(text)
          case .noSelection: return .nothingSelected
          case .refused(let why): return .blocked(why)
          }
        }()
        renderMenu(
          into: currentMenu,
          state: currentViewState(
            quickAdd: quickAdd, quickAddContext: readContext,
            lastDictationTarget: lastDictationTarget,
            // #5047: sampled only when the menu opens; icon updates pass nil.
            overlayCard: actions.overlayCard(), recoveryDiscard: actions.recoveryDiscard()))
      }
      updateIcon()
    }
  }
}

/// The menu-action callbacks, packaged into one `Sendable` struct so the
/// architecture ceiling parser scores them as a single collaborator slot.
struct MenuBarActions: Sendable {
  /// Open Quick Add on the text the menu read while the user's own app was still frontmost (#2412).
  /// Takes the CONTEXT as well as the result (#2465): the click path may fall back to a synthetic
  /// Copy, and that chord must be aimed at the process the render-time read sampled.
  let addSelectedWord:
    @MainActor (SelectionReader.Result, SelectionReader.AcquisitionContext) ->
      Void
  let continueOnboarding: @MainActor () -> Void
  /// Open the unified window on History (#3454).
  let openMainWindow: @MainActor () -> Void
  /// Open the help website (#3454).
  let openHelpCenter: @MainActor () -> Void
  /// The inputs for the Microphone submenu, in the Settings dropdown's order, read when the menu
  /// is built (#3454). Plain values: this file may not import the Audio module.
  let microphoneChoices: @MainActor () -> [MicrophoneMenuChoice]
  /// Choose this input ("" is Auto) through the shared microphone-choice owner (#3479, #4021).
  /// The owner checks at click time that a device is still plugged in, because the cached list
  /// behind `microphoneChoices` can still hold a mic unplugged while the menu was open, and saves
  /// only the latest choice.
  let chooseMicrophone: @MainActor (String) -> Void
  /// Open the unified window on the Transcribe a File page (#2772).
  let openTranscribeFile: @MainActor () -> Void
  let openPermissions: @MainActor () -> Void
  /// #3438: what the AI polish setup line is about, or nil when it does not show, evaluated live
  /// by the warning monitor at the moment the menu is built; and what clicking it does (open
  /// Settings on AI Polish), given what the line showed.
  /// #4721: about dictation's engine, the summary engine or both; opens AI Polish while
  /// dictation's engine needs it, otherwise the Summaries tab.
  let polishSetupWarning: @MainActor () -> PolishSetupWarningSubjects?
  let openAIPolish: @MainActor (PolishSetupWarningSubjects) -> Void
  let toggleRecording: @MainActor () async -> Void
  /// #3972: EnviousMeet's phase now, or nil before it exists.
  let meetingPhase: @MainActor () -> MeetingCoordinator.Phase?
  /// #3972: a Start from the menu, through `MeetingStartFlow` (which may open the page first).
  let requestMeetingStart: @MainActor () async -> Void
  let stopMeeting: @MainActor () async -> Void
  /// #3972 R34: what the meeting block shows now, or nil before EnviousMeet exists.
  let meetingMenuFacts: @MainActor () -> MeetingsPresentation.MenuFacts?
  /// #3972 R34: open History on this meeting (live or being transcribed).
  let showMeeting: @MainActor (UUID) -> Void
  let quit: @MainActor () -> Void
  /// The newest reusable dictation, for the Paste Last row (#3106). A snapshot for rendering.
  let lastDictation: @MainActor () -> (id: UUID, text: String)?
  /// Paste the dictation with this row id into this application (#3106), both sampled at menu-open.
  let pasteLastDictation: @MainActor (UUID?, NSRunningApplication?) -> Void
  /// #4845 D-F: the selected AI polish model's download as the menu line shows it, read live from
  /// its runtime when the menu is built and on the open-menu tick; nil when there is none.
  var polishDownload: @MainActor () -> PolishDownloadLine? = { nil }
  /// #4845: open Settings on AI Polish from the downloading line.
  var openAIPolishForDownload: @MainActor () -> Void = {}
  /// #4845: resume this exact model's paused download, if it is still the selection and paused.
  var resumePolishDownload: @MainActor (LocalPolishModelID) -> Void = { _ in }
  /// A recovery attempt that has blocked a requested dictation.
  var recoveryDiscard: @MainActor () -> RecoveryDiscardOffer? = { nil }
  var performRecoveryDiscard: @MainActor (RecoveryDiscardOffer) -> Void = { _ in }
  /// #5047: the persistent overlay card the host is showing now, as a menu section, or nil.
  var overlayCard: @MainActor () -> OverlayCardMenu? = { nil }
  /// #5047: answer that card with one of its choices (the director re-checks both).
  var performOverlayCardAction: @MainActor (PresentationID, PillAction) -> Void = { _, _ in }
  /// #5613: the finished-file card that is up now, or nil; and its Open.
  var fileNotice: @MainActor () -> FileImportFinishedCard.Notice? = { nil }
  var openFileNotice: @MainActor () -> Void = {}
  /// #5005: whether the Record and translate key is live now, so a greyed key never hides a hint.
  var recordTranslatedEligible: @MainActor () -> Bool = { false }
}

/// #4845 D-F: what the AI polish slot shows for a download.
enum PolishDownloadLine: Equatable {
  /// A real transfer with a known fraction (0...1).
  case downloading(model: LocalPolishModelID, fraction: Double)
  /// Stopped with progress kept; Resume continues it.
  case paused(model: LocalPolishModelID)
}

/// #4845 D-F: the two decisions behind the slot's download line, as plain functions of the live
/// facts, so the composition root and the tests use the same rule.
enum PolishDownloadMenu {
  /// What the line shows for the selected bundled model: a real transfer with a known fraction,
  /// or paused; verifying shows nothing, and a failure keeps the existing warning.
  static func line(
    setupComplete: Bool, selected: LocalPolishModelID, installState: EGOneInstallState?
  ) -> PolishDownloadLine? {
    guard setupComplete, let installState else { return nil }
    switch installState {
    case .downloading(let fraction, _): return .downloading(model: selected, fraction: fraction)
    // An update that stopped with its partial bytes kept resumes the same way (Setup's Practice
    // note points here). An update that never started has nothing to resume: the existing
    // warning row keeps the slot, and Settings offers to start it.
    case .paused, .updatePaused(resumable: true, _): return .paused(model: selected)
    case .notInstalled, .updatePaused(resumable: false, _), .verifying, .installed, .failed:
      return nil
    }
  }

  /// Resume from the line built for `shown`: only while it is still the selection and still
  /// paused (a stale line starts nothing). Returns whether it started.
  @discardableResult
  static func resume(
    _ shown: LocalPolishModelID, selected: LocalPolishModelID, installState: EGOneInstallState?,
    start: () -> Void
  ) -> Bool {
    guard shown == selected, let installState else { return false }
    switch installState {
    case .paused, .updatePaused(resumable: true, _): break
    case .notInstalled, .updatePaused(resumable: false, _), .downloading, .verifying, .installed,
      .failed:
      return false
    }
    start()
    return true
  }
}

/// The model a Resume line was built for, carried on the menu item to its click.
final class PolishDownloadModelBox: NSObject {
  let model: LocalPolishModelID
  init(_ model: LocalPolishModelID) { self.model = model }
}

/// What the Paste Last Dictation row shows and carries to its click (#3106).
struct LastDictationMenuState: Equatable {
  let rowID: UUID
  /// The greyed preview line. Display only; the paste re-reads the row by id.
  let preview: String
  /// The application frontmost when the menu opened, or nil when the menu was built without that
  /// sample (a click then refuses rather than pasting into whatever is in front).
  let target: NSRunningApplication?

  /// The approved preview: the first line only, then the shared bounded display at 30 characters.
  /// Leading blank lines are skipped first, so a dictation that opens with a newline previews its
  /// words rather than an empty row; only lines AFTER the first one with text are cut.
  static let previewCharacters = 30

  static func preview(of text: String) -> String {
    let body = text.drop(while: { $0.isWhitespace || $0.isNewline })
    let firstLine = body.prefix(while: { !$0.isNewline })
    return HeardWordDisplay.bounded(String(firstLine), characters: previewCharacters)
  }
}

/// What one rendered Quick Add row carries to its own click (#2465).
///
/// **Both halves or neither.** The result is what the panel is told; the context is which
/// application it was read from, from the same sample. Carrying the result alone is what forced the
/// click path to re-read before #2412, and carrying a context taken later would post a Copy chord at
/// whatever came forward since — the two defects this pairing exists to close, one from each end.
///
/// On the menu ITEM rather than on the controller, which is AppKit's own place for it: a field on
/// the controller would be one value shared by every render and could drift from the title beside
/// it, and it would spend a stored-property slot the ceiling test already refused once.
struct QuickAddMenuSelection {
  let result: SelectionReader.Result
  let context: SelectionReader.AcquisitionContext
}

/// What the Quick Add row has to say, in the three states a selection read can produce.
///
/// **Three, because a `String?` can only hold two** — and the two it collapsed were "you selected
/// nothing" and "we could not read what you selected", which need opposite treatment. The first is
/// nothing to report; the second is the user's Accessibility permission being off, which is exactly
/// the thing this door exists to be reliable about.
enum QuickAddMenuState: Equatable {
  /// A readable selection. The row names it and can be chosen.
  case ready(String)
  /// The read succeeded and there was nothing selected. Inert.
  case nothingSelected
  /// The read was refused. Enabled, so the panel can state the reason — and it CARRIES that reason,
  /// because the panel must be handed the outcome we measured rather than re-deriving it.
  ///
  /// **Dropping the refusal is what made the re-read necessary.** With only "blocked", the click
  /// path had to ask again, without the menu's cap, so a stalled Accessibility provider stalled the
  /// panel instead of the menu and the bound bought nothing. Cloud review, PR #2427. Since #3986 a
  /// carried `noFocusedElement` alone is re-read, with that same cap, from the same app only.
  ///
  /// It changes no display: every refusal renders the same row. Information kept, not shown.
  case blocked(SelectionReader.Refusal)

  /// The read outcome behind this state, for handing to the panel.
  ///
  /// **On the state rather than on the controller, and not merely to satisfy a ceiling.** It answers
  /// a different question from `quickAddItem`: that one decides what the row LOOKS like, this one
  /// decides what the panel is TOLD, and neither needs the controller. They were one function's job
  /// once, which is how the refusal came to be dropped on the way through.
  var selectionResult: SelectionReader.Result {
    switch self {
    case .ready(let text): return .text(text)
    case .nothingSelected: return .noSelection
    case .blocked(let why): return .refused(why)
    }
  }
}

/// Immutable snapshot the menu and icon render from. Extracting it makes
/// `renderMenu` / `iconState` pure functions over a value, which is what makes
/// the menu surface deterministically golden-testable.
struct MenuBarViewState: Equatable {
  /// The Quick Add chord as readable text, or nil when there is nothing sensible to show (#2412).
  ///
  /// On the state for the same reason as the selection: `renderMenu` is pure over this value, and
  /// reading `settings` inside it would end that.
  let quickAddShortcut: String?

  /// The application the Quick Add read was taken from, from that same sample (#2465).
  ///
  /// On the state for the same reason the selection is: `renderMenu` is pure over this value, and
  /// re-deriving it inside would end that — and re-deriving is also the specific defect, because a
  /// later sample can describe a different app from the one the row was drawn for.
  let quickAddContext: SelectionReader.AcquisitionContext

  /// Whether the clipboard fallback may run, which decides whether an empty read is OFFERED or
  /// asserted (#2465). See `quickAddItem`.
  let quickAddFallbackEnabled: Bool

  /// What the Quick Add row has to say (#2412).
  ///
  /// On the state rather than read inside `renderMenu`, which is pure over this value — that purity
  /// is what makes the whole menu surface golden-testable.
  let quickAdd: QuickAddMenuState
  let pipelineState: PipelineState
  let asrLabel: String
  let llmLabel: String
  let onboardingComplete: Bool
  let vadAutoStop: Bool
  let vadSilenceTimeout: Double
  let showAccessibilityWarning: Bool
  /// Which Accessibility warning line the menu shows (#4532 W1'' stuck, #4923 Choose Apps).
  var accessibilityWarningLine: MenuBarController.AccessibilityWarningLine = .notAllowed
  /// #2549: no separate `PermissionsService` property — populated directly
  /// from `permissions.microphonePermissionIsDenied`, mirroring how
  /// `showAccessibilityWarning` above is populated from its own live/cached
  /// property.
  let showMicrophoneWarning: Bool
  let hasUpdater: Bool
  /// #1019: a non-critical update is waiting to install.
  var updateAvailable: Bool = false
  /// #3441: the user's "Update alert in menu bar" switch. Read only by `iconState`; the menu's
  /// update item does not depend on it.
  var showUpdateAlert: Bool = true
  /// #1019: the pending update's display version (e.g. "2.1.4"), for the
  /// dropdown item copy.
  var updateDisplayVersion: String? = nil
  /// #1019: whether install is permitted right now — false whenever dictation
  /// is active (record / load / transcribe / polish), so a relaunch never kills
  /// in-flight work.
  var installEnabled: Bool = false
  /// #1047: current window-appearance preference, for the Appearance submenu checkmark.
  var appearancePreference: AppearancePreference = .system
  /// #3106: the Paste Last chord as readable text, or nil when `.pasteLast` does not own it.
  var pasteLastShortcut: String? = nil
  /// #3438: what the chosen AI polish model's unfinished setup is (monitor's menu surface), or
  /// nil. Display only; deliberately not read by `iconState`.
  var polishSetupWarning: PolishSetupWarningSubjects? = nil
  /// #4845 D-F: the selected AI polish model's download line, or nil. Takes the slot over the
  /// warning while present; display only, not read by `iconState`.
  var polishDownload: PolishDownloadLine? = nil
  /// #3106: the Paste Last row's content, or nil when nothing may be reused (row disabled).
  var lastDictation: LastDictationMenuState? = nil
  /// #3454: the Microphone submenu's inputs (Auto is added by `renderMenu`).
  var microphoneChoices: [MicrophoneMenuChoice] = []
  /// #3454: the saved choice (`preferredInputDeviceIDOverride`), "" for Auto; it decides the
  /// checkmark, as it does in Settings.
  var microphoneSelection: String = ""
  /// #3972 R34: the meeting block, empty when EnviousMeet is not there yet.
  var meetingItems: [MeetingsPresentation.MenuItem] = []
  /// #3972: a meeting is starting, recording or stopping; read by `iconState`.
  var meetingCapturing: Bool = false
  /// #5047: the persistent overlay card on screen when the menu opened, or nil. Display only.
  var overlayCard: OverlayCardMenu? = nil
  var recoveryDiscard: RecoveryDiscardOffer? = nil
}

/// #5047: what a card choice in the menu answers, carried on the item.
final class OverlayCardChoiceBox: NSObject {
  let presentation: PresentationID
  let action: PillAction

  init(presentation: PresentationID, action: PillAction) {
    self.presentation = presentation
    self.action = action
  }
}

/// One input in the Microphone submenu (#3454): its UID and its Settings dropdown title.
struct MicrophoneMenuChoice: Equatable {
  let uid: String
  let title: String
}

extension MenuBarItemID {
  /// #3438: the "Finish setting up AI polish" line.
  static let polishSetup = NSUserInterfaceItemIdentifier("menu.polishSetup")
  /// #4845: the AI polish download line (the same slot as the setup line).
  static let polishDownload = NSUserInterfaceItemIdentifier("menu.polishDownload")
  /// #4845: the separator that closes the AI polish slot; the open-menu tick inserts before it.
  static let polishSlotEnd = NSUserInterfaceItemIdentifier("menu.polishSlotEnd")
  /// #5047: a persistent overlay card's choice at the top of the menu.
  static let overlayCardChoice = NSUserInterfaceItemIdentifier("menu.overlayCardChoice")
  static let recoveryDiscard = NSUserInterfaceItemIdentifier("menu.recoveryDiscard")
}

/// Late binding for the settings change hook, which is installed before the menu bar exists
/// (#3441).
@MainActor
final class MenuBarControllerHolder {
  weak var controller: MenuBarController?
}
