import EnviousWisprAppKit
import EnviousWisprDesktopEffects
import SwiftUI

/// The production composition root (#2455 C1, issue #2458).
///
/// **What this module owns.** `WisprBootstrapper` takes a REQUIRED, non-defaulted
/// `makeHotkeyEffects`, so `EnviousWisprAppKit` exposes no implicit production
/// assembly path, and this is the only place a live implementation is named. That
/// is the ownership grounded review r2 demanded when it rejected "a passive
/// forwarding module would preserve the wording while changing nothing".
///
/// **Why the choice has to live here.** `EnviousWisprTests` declares
/// `EnviousWisprAppKit` and `EnviousWisprServices`, and NOT
/// `EnviousWisprDesktopEffects`. After C2 the Carbon and `NSEvent` calls live only
/// in that module.
///
/// What stops a unit test reaching them is `scripts/check-dependency-direction.sh`,
/// which scans the test targets and rejects that module by name — NOT the module
/// graph. Under Xcode the graph does not enforce itself: an undeclared import of
/// that module from the test target compiles and links (measured 2026-08-26).
/// C0's environment tripwire (#2457) stood in front of that gap; C5 (#2462) can
/// retire it for hotkeys now that the gate covers them.
@MainActor
package final class LiveApplication {
  /// App-lifetime owner of the bootstrapper, through the sequencer that decides when it is
  /// built (#3252). The shell strongly retains this `LiveApplication` in `@State`; the
  /// delegate's reference is `weak`, exactly as it was before this module existed. Mounted
  /// SwiftUI roots may also retain the bootstrapper, but its lifetime does not depend on them.
  private let sequencer: LaunchSequencer<WisprBootstrapper>

  /// Present only when this launch is offered the Move EnviousWispr question before the app
  /// starts (#3252): a download copy running from a temporary or read-only location whose offer
  /// is due. A healthy launch has none and runs none of that code.
  private let offerDriver: LaunchOfferDriver<WisprBootstrapper>?
  private let relocationPlan: RelocationLaunchPlan
  private let preflightShareNotices = PreflightShareNoticeGate()
  private var pendingPreflightClaims: [SharedMediaTransfer.Claim] = []

  package init() {
    // Construction stays synchronous and in this order for the same reason it
    // always has: home construction must keep its pre-#919 ordering, and the
    // delegate must be attached before `applicationWillFinishLaunching` fires.
    // One stateless live type conforms to both protocols, and the same instance
    // fills both fields of `DesktopPresentationEffects`.
    let presentation = LiveDesktopPresentationEffects()
    // #3252: the launch decision is synchronous and cheap and builds none of the heavy graph.
    // When it says "offer first" the bootstrapper is not built until the person has answered;
    // otherwise the sequencer builds it right here, in the same position as before.
    let relocation = RelocationLaunchPlan(
      presentation: DesktopPresentationEffects(application: presentation, panels: presentation),
      relauncher: LiveRelocationRelauncher())
    let sequencer = LaunchSequencer(startImmediately: !relocation.offersFirst) {
      let bootstrapper = WisprBootstrapper(
        makeHotkeyEffects: { LiveDesktopHotkeyEffects() },
        presentationEffects: DesktopPresentationEffects(
          application: presentation, panels: presentation),
        // #3062: the one place the real scroll-wheel monitor is chosen.
        scrollWheelMonitor: LiveScrollWheelMonitor(),
        // #3545: the one place the real Settings key monitor is chosen.
        settingsKeyMonitor: LiveSettingsKeyMonitor(),
        // #4611: the one place the real History click watcher is chosen.
        historyClickMonitor: LiveHistoryClickMonitor(),
        // #5652: the one place the real Apple Notes requests are chosen. Only the setup window's
        // may make macOS ask for the permission.
        appleNotesSetupEvents: LiveAppleNotesEvents(askUserIfNeeded: true),
        appleNotesSendEvents: LiveAppleNotesEvents(askUserIfNeeded: false),
        // #4528 D5: the one place the real Setup shortcut rehearsal listener is chosen.
        setupShortcutMonitor: LiveSetupShortcutMonitor(),
        historyScrollMonitor: LiveHistoryScrollMonitor(),
        relocationRelauncher: LiveRelocationRelauncher(),
        // #2455 C4: the pill. `makePanel` is a factory rather than an instance
        // because the host builds its panel lazily, on first presentation.
        overlayEffects: DesktopOverlayEffects(
          makePanel: { LiveOverlayPanelDriver() },
          makeKeyCapablePanel: { LiveOverlayPanelDriver(canBecomeKey: true) },
          workspace: LiveWorkspaceObserver()),
        // #1413: the two live desktop mutations behind the other-audio hold.
        otherAudioEffects: OtherAudioEffects(
          volume: LiveOutputVolumeEffects(), media: LiveMediaPlaybackEffects(),
          requestBluetoothFormat: LiveHeadsetFormatEffect.request,
          restoreBluetoothRate: LiveHeadsetFormatEffect.restore,
          openBluetoothLink: LiveBluetoothLink.open))
      bootstrapper.installLiveStickyPasteProvider()
      return bootstrapper
    }
    self.relocationPlan = relocation
    self.sequencer = sequencer
    offerDriver = LaunchOfferDriver(sequencer: sequencer, plan: relocation)
    sequencer.onStart { [weak self] target in
      self?.deliverPendingPreflightClaims(to: target)
    }
    preflightShareNotices.setWillPresent { [weak self] notice in
      // Once the user is explicitly shown the Move-to-Applications refusal asking them to
      // share again, drop retained preflight claims so declining Move does not later import
      // behind their back and collide with a retry (.importInUse).
      if notice == .moveToApplications {
        self?.pendingPreflightClaims.removeAll()
      }
    }
  }

  // MARK: - Scene surface

  /// The app's name, available before the bootstrapper exists (#3252): the hidden menu bar
  /// scene's title and the Window menu command's label (#4842).
  package var appName: String { LaunchWindowIdentity.mainTitle }

  /// #4842: the Window menu's EnviousWispr command. Nothing to show before the bootstrapper
  /// exists (a relocation offer is still open), so it does nothing then.
  package func showMainWindow() {
    sequencer.target?.showMainWindow()
  }

  /// The app's menu commands: Edit › Find Settings (#3482), and Window › EnviousWispr, which
  /// brings back the main window (#4842: a SwiftUI `Window` scene used to add it). Built here,
  /// not on the bootstrapper, whose public surface stays the lifecycle forwards and view
  /// factories.
  @CommandsBuilder
  package func mainWindowCommands() -> some Commands {
    FindSettingsCommand()
    MainWindowMenuCommand(title: appName, show: { [weak self] in self?.showMainWindow() })
  }
  /// #3147 PR3: one transcript opened in its own window.
  package var transcriptWindowID: String { TranscriptWindowIdentity.sceneID }
  package var transcriptWindowTitle: String { TranscriptWindowIdentity.title }
  package func transcriptWindowContent(rowID: UUID) -> some View {
    LaunchGate(sequencer) { $0.transcriptWindowContent(rowID: rowID) }
  }

  // MARK: - Lifecycle surface

  package func applicationWillFinishLaunching() {
    // #4849: FIRST, on every launch path: our menu bar icon's status item must exist before
    // SwiftUI builds the hidden menu bar scene, so ours keeps AppKit's `Item-0` (saved position,
    // visibility, first-run placement).
    MenuBarStatusItem.reserveAtLaunch()
    sequencer.applicationWillFinishLaunching()
    // #2377 Phase 6: arm the DEBUG marker sink in the callback BEFORE the
    // measured one, and AFTER this callback's own production work.
    //
    // Before `applicationDidFinishLaunching` because that interval is what is
    // measured, and the sink's one-time setup must not land inside it. After the
    // forwarding above because #739 requires Sparkle's cross-launch correlation
    // to run at the earliest callback, and putting measurement in front of it
    // would make a DEBUG instrument the first thing a launch does.
    //
    // #2455 C1: this moved down from the shell's `AppDelegate` so the executable
    // imports only this module. It still brackets the same bootstrapper production
    // call in the same order. The measured interval now EXCLUDES the shell's weak
    // `application` lookup and the dispatch into this type, which were previously
    // inside it; production lifecycle ordering is unchanged.
    #if DEBUG
      OverlayFirstRenderMarkers.prepare()
    #endif
  }
  package func applicationDidFinishLaunching() {
    // #2377 Phase 6: DEBUG-only measurement of this forwarding call, which is
    // where launch work happens. `capture` reads the clock and nothing else; the
    // environment read, the string and the write all run in `emit`, after the
    // interval has closed.
    #if DEBUG
      let launchEnter = OverlayFirstRenderMarkers.capture(.launchEnter)
    #endif
    sequencer.applicationDidFinishLaunching()
    #if DEBUG
      OverlayFirstRenderMarkers.emit(
        launchEnter, OverlayFirstRenderMarkers.capture(.launchExit))
    #endif
    // #3252: only a bad-location launch has a driver. It offers the move on a later run-loop
    // turn, after this callback has returned, so the app can become active first.
    offerDriver?.didFinishLaunching()
    Task { await Self.retireAbandonedShareFiles() }
  }

  @concurrent
  private static func retireAbandonedShareFiles() async {
    SharedMediaTransfer.live()?.retireExpired()
  }

  package func applicationOpenFiles(_ urls: [URL]) {
    guard let transfer = SharedMediaTransfer.live(),
      urls.count == 1, let url = urls.first, transfer.recognizes(url)
    else { return }
    guard let claim = transfer.claim(url) else {
      // The original URL is gone after a cancellation or another delivery claimed it.
      if FileManager.default.fileExists(atPath: url.path) {
        if sequencer.phase == .started {
          SharedMediaNotice.unavailable.present()
        } else {
          enqueuePreflightShareNotice(.unavailable)
        }
      }
      return
    }
    guard sequencer.phase == .started, let target = sequencer.target else {
      guard !relocationPlan.isHandoffCommitted, sequencer.phase != .terminal else { return }
      pendingPreflightClaims.append(claim)
      enqueuePreflightShareNotice(.moveToApplications)
      return
    }
    target.openSharedMedia(claim)
  }

  private func deliverPendingPreflightClaims(to target: WisprBootstrapper) {
    guard !pendingPreflightClaims.isEmpty, !relocationPlan.isHandoffCommitted else {
      pendingPreflightClaims.removeAll()
      return
    }
    let claims = pendingPreflightClaims
    pendingPreflightClaims.removeAll()
    preflightShareNotices.cancelPending(.moveToApplications)
    for claim in claims {
      target.openSharedMedia(claim)
    }
  }

  private func enqueuePreflightShareNotice(_ notice: SharedMediaNotice) {
    preflightShareNotices.enqueue(notice) { [sequencer, relocationPlan] queuedNotice in
      guard !relocationPlan.isHandoffCommitted else { return .ineligible }
      switch sequencer.phase {
      case .waiting:
        return relocationPlan.isOfferPending ? .awaitOfferOrProgress : .eligibleStandalone
      case .started:
        // If startup finished normally before an `.unavailable` notice opened, still show it;
        // `.moveToApplications` is suppressed once `deliverPendingPreflightClaims` imports claims.
        return queuedNotice == .unavailable ? .eligibleStandalone : .ineligible
      case .starting, .terminal:
        return .ineligible
      }
    }
  }

  package func applicationShouldHandleReopen() -> Bool {
    sequencer.applicationShouldHandleReopen()
  }
  package func applicationDidBecomeActive() {
    sequencer.applicationDidBecomeActive()
  }
  package func applicationShouldTerminate(reply: @escaping @MainActor (Bool) -> Void) -> Bool {
    sequencer.applicationShouldTerminate(reply: reply)
  }
  package func applicationWillTerminate() {
    WisprBootstrapper.clearLiveStickyPasteProvider()
    pendingPreflightClaims.removeAll()
    sequencer.applicationWillTerminate()
  }
}
