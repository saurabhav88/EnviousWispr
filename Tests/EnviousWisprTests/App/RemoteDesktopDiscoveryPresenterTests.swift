import AppKit
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprPipeline
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5073. Product Outcome: when these fail, a user dictating into a recognized third-party remote
/// desktop app while `Remote desktop paste` is Off either never discovers the experimental
/// auto-paste setting, gets nagged repeatedly after dismissing it, or loses the fallback pill when
/// the card cannot show.
@MainActor
@Suite("Remote desktop paste discovery card (#5073)", .tags(.productOutcome))
struct RemoteDesktopDiscoveryPresenterTests {

  @MainActor
  final class FakeOverlay: OverlayPresenting {
    var slotIsFree = true
    var defersResult = false
    var deferredHostAccepts = true
    private(set) var requests = 0
    private(set) var shownModels: [RemoteDesktopDiscoveryCardModel] = []
    private(set) var currentReceipt: PillReceipt?
    private var onOpenSettings: (() -> Void)?
    private var onDontShowAgain: (() -> Void)?
    private var onExpire: (() -> Void)?
    private var heldIsStillWanted: (() -> Bool)?
    private var heldResult: ((PillPresentationResult) -> Void)?
    private var heldReceipt: PillReceipt?

    var cardIsShowing: Bool { currentReceipt != nil }
    var featureSlotIsAvailable: Bool { slotIsFree }

    func present(_ request: PillRequest) -> PillReceipt? {
      guard
        case .remoteDesktopDiscovery(
          let model, let isStillWanted, let openSettings, let dontShowAgain, let expire) = request
      else { return nil }
      requests += 1
      guard slotIsFree else { return nil }
      shownModels.append(model)
      heldIsStillWanted = isStillWanted
      onOpenSettings = openSettings
      onDontShowAgain = dontShowAgain
      onExpire = expire
      let receipt = PillReceipt(presentationID: PresentationID())
      currentReceipt = receipt
      slotIsFree = false
      return receipt
    }

    @discardableResult
    func present(_ request: PillRequest, onResult: @escaping (PillPresentationResult) -> Void)
      -> PillReceipt?
    {
      guard let receipt = present(request) else {
        onResult(.notPresented)
        return nil
      }
      guard defersResult else {
        let wanted = heldIsStillWanted?() ?? true
        heldIsStillWanted = nil
        if wanted {
          onResult(.presented(receipt))
        } else {
          currentReceipt = nil
          slotIsFree = true
          onResult(.notPresented)
        }
        return receipt
      }
      heldResult = onResult
      heldReceipt = receipt
      return receipt
    }

    func releaseDeferredResult() {
      guard let sink = heldResult else { return }
      heldResult = nil
      let receipt = heldReceipt
      heldReceipt = nil
      let isStillWanted = heldIsStillWanted
      heldIsStillWanted = nil
      guard let receipt, receipt == currentReceipt else {
        sink(.notPresented)
        return
      }
      guard isStillWanted?() ?? true else {
        currentReceipt = nil
        slotIsFree = true
        sink(.notPresented)
        return
      }
      if deferredHostAccepts {
        sink(.presented(receipt))
      } else {
        currentReceipt = nil
        slotIsFree = true
        sink(.notPresented)
      }
    }

    func pressOpenSettings() { onOpenSettings?() }
    func pressDontShowAgain() { onDontShowAgain?() }
    func fireExpiry() {
      currentReceipt = nil
      slotIsFree = true
      onExpire?()
    }

    func displaceCard() {
      currentReceipt = nil
      slotIsFree = true
    }

    func preemptWithOtherOccupant() {
      currentReceipt = PillReceipt(presentationID: PresentationID())
      slotIsFree = false
    }

    func update(_ update: PillUpdate) {}

    func dismissCurrent(_ mode: PillDismissal) {
      currentReceipt = nil
      slotIsFree = true
    }

    func dismissIfCurrent(_ receipt: PillReceipt) {
      guard currentReceipt == receipt else { return }
      currentReceipt = nil
      slotIsFree = true
    }

    func isCurrent(_ receipt: PillReceipt) -> Bool {
      currentReceipt == receipt
    }
  }

  private struct DummyState: PipelineStateProtocol {
    let activity: PipelineActivity
  }

  private func makeDefaults() throws -> UserDefaults {
    try #require(TestDefaults.suite("RemoteDesktopDiscoveryPresenterTests.\(UUID().uuidString)"))
  }

  private func makeTranscript(
    pasteTier: String = "clipboard_only",
    fallbackReason: ClipboardFallbackReason = .remoteCopied
  ) -> Transcript {
    var metrics = ExecutionMetrics(pasteTier: pasteTier)
    if fallbackReason != .standard {
      metrics.clipboardFallbackReason = fallbackReason.rawValue
    }
    return Transcript(
      text: "Hello remote desktop",
      duration: 1.5,
      metrics: metrics
    )
  }

  @Test("card copy names the remote app and falls back cleanly when blank")
  func copyNamesAppOrFallsBack() {
    let named = RemoteDesktopDiscoveryCardModel(appName: "  Citrix Viewer  ")
    #expect(named.title == "Copied for Citrix Viewer")
    #expect(
      named.line
        == "EnviousWispr copies instead of pasting in remote desktop apps by default. You can try experimental auto-paste in Settings."
    )
    #expect(!named.title.contains("—") && !named.title.contains("–"))
    #expect(!named.line.contains("—") && !named.line.contains("–"))

    let blank = RemoteDesktopDiscoveryCardModel(appName: "   ")
    #expect(blank.title == "Copied for remote desktop")

    let announcement = PillCatalog.announcement(for: .remoteDesktopDiscovery(named))
    #expect(announcement == .medium(named.announcement))
  }

  @Test("once per launch: first shown take spends allowance, second take falls back")
  func oncePerLaunchCadence() throws {
    let overlay = FakeOverlay()
    let defaults = try makeDefaults()
    let presenter = RemoteDesktopDiscoveryPresenter(
      overlay: overlay, isEligibleSettingState: { true }, openSettings: {}, defaults: defaults,
      log: { _ in })

    #expect(presenter.canOffer)
    #expect(presenter.offer(appName: "Citrix Viewer") == true)
    #expect(overlay.cardIsShowing)
    #expect(overlay.shownModels.last?.title == "Copied for Citrix Viewer")
    #expect(!presenter.canOffer)

    // After the 3-second auto-dismiss fires, the presenter clears its shown state immediately
    // (before any `canOffer` / `reconcile` call) and stays quiet for the rest of this launch.
    overlay.fireExpiry()
    #expect(!overlay.cardIsShowing)
    #if DEBUG
      #expect(!presenter.isShowingForTesting)
    #endif
    #expect(!presenter.canOffer)
    #expect(presenter.offer(appName: "Parsec") == false)
    #expect(overlay.requests == 1)

    // A fresh launch (new presenter instance against the same defaults) can offer once again.
    let nextLaunch = RemoteDesktopDiscoveryPresenter(
      overlay: overlay, isEligibleSettingState: { true }, openSettings: {}, defaults: defaults,
      log: { _ in })
    #expect(nextLaunch.canOffer)
    #expect(nextLaunch.offer(appName: "Parsec") == true)
    #expect(overlay.shownModels.last?.title == "Copied for Parsec")
  }

  @Test("refused or cancelled presentation keeps allowance and deferred refusal restores compact pill")
  func refusalKeepsLaunchAllowance() throws {
    let overlay = FakeOverlay()
    overlay.slotIsFree = false
    let defaults = try makeDefaults()
    var compactFallbacks = 0
    let presenter = RemoteDesktopDiscoveryPresenter(
      overlay: overlay, isEligibleSettingState: { true }, openSettings: {}, defaults: defaults,
      log: { _ in })

    // Synchronous refusal returns false (caller shows compact pill) without firing deferred callback.
    #expect(
      presenter.offer(
        appName: "Citrix Viewer", fallbackToCompactNotice: { compactFallbacks += 1 }) == false)
    #expect(compactFallbacks == 0)
    #expect(presenter.canOffer)

    // Deferred host refusal restores the compact pill once and keeps the launch allowance.
    overlay.slotIsFree = true
    overlay.defersResult = true
    overlay.deferredHostAccepts = false
    #expect(
      presenter.offer(
        appName: "Citrix Viewer", fallbackToCompactNotice: { compactFallbacks += 1 }) == true)
    overlay.releaseDeferredResult()
    #expect(!overlay.cardIsShowing)
    #expect(compactFallbacks == 1)
    #expect(presenter.canOffer)

    // Deferred preemption by another occupant does NOT fire the compact fallback.
    #expect(
      presenter.offer(
        appName: "Citrix Viewer", fallbackToCompactNotice: { compactFallbacks += 1 }) == true)
    overlay.preemptWithOtherOccupant()
    overlay.releaseDeferredResult()
    #expect(compactFallbacks == 1)
    #expect(presenter.canOffer)

    // Deferred presentation finally succeeds and spends the allowance without firing fallback.
    overlay.displaceCard()
    overlay.deferredHostAccepts = true
    #expect(
      presenter.offer(
        appName: "Citrix Viewer", fallbackToCompactNotice: { compactFallbacks += 1 }) == true)
    overlay.releaseDeferredResult()
    #expect(overlay.cardIsShowing)
    #expect(compactFallbacks == 1)
    #expect(!presenter.canOffer)
  }

  @Test("Don't show again permanently mutes across launches")
  func dontShowAgainPersists() throws {
    let overlay = FakeOverlay()
    let defaults = try makeDefaults()
    let presenter = RemoteDesktopDiscoveryPresenter(
      overlay: overlay, isEligibleSettingState: { true }, openSettings: {}, defaults: defaults,
      log: { _ in })

    #expect(presenter.offer(appName: "Windows App") == true)
    overlay.pressDontShowAgain()
    #expect(!overlay.cardIsShowing)
    #expect(presenter.isPermanentlyMuted)
    #expect(defaults.bool(forKey: RemoteDesktopDiscoveryPresenter.dismissedDefaultsKey) == true)

    let nextLaunch = RemoteDesktopDiscoveryPresenter(
      overlay: overlay, isEligibleSettingState: { true }, openSettings: {}, defaults: defaults,
      log: { _ in })
    #expect(!nextLaunch.canOffer)
    #expect(nextLaunch.offer(appName: "Windows App") == false)
  }

  @Test("Open Settings dismisses card, invokes navigation, and does not permanently mute")
  func openSettingsNavigatesWithoutPermanentMute() throws {
    let overlay = FakeOverlay()
    let defaults = try makeDefaults()
    var opened = 0
    let presenter = RemoteDesktopDiscoveryPresenter(
      overlay: overlay, isEligibleSettingState: { true }, openSettings: { opened += 1 },
      defaults: defaults, log: { _ in })

    #expect(presenter.offer(appName: "Jump Desktop") == true)
    overlay.pressOpenSettings()
    #expect(!overlay.cardIsShowing)
    #expect(opened == 1)
    #expect(!presenter.isPermanentlyMuted)
    #expect(!presenter.canOffer)

    // Next launch can show again if the user left the setting Off.
    let nextLaunch = RemoteDesktopDiscoveryPresenter(
      overlay: overlay, isEligibleSettingState: { true }, openSettings: {}, defaults: defaults,
      log: { _ in })
    #expect(nextLaunch.canOffer)
  }

  @Test("enabling remote desktop paste withdraws any open or pending card")
  func settingChangeWithdrawsCard() throws {
    let overlay = FakeOverlay()
    let defaults = try makeDefaults()
    var eligible = true
    let presenter = RemoteDesktopDiscoveryPresenter(
      overlay: overlay, isEligibleSettingState: { eligible }, openSettings: {}, defaults: defaults,
      log: { _ in })

    // Pending card withdrawn without spending launch allowance, restoring compact pill once.
    var compactFallbacks = 0
    overlay.defersResult = true
    #expect(
      presenter.offer(
        appName: "Citrix Viewer", fallbackToCompactNotice: { compactFallbacks += 1 }) == true)
    eligible = false
    presenter.reconcile()
    overlay.releaseDeferredResult()
    #expect(!overlay.cardIsShowing)
    #expect(compactFallbacks == 1)

    // Turning it back Off still has the launch allowance since the card never rendered.
    eligible = true
    overlay.defersResult = false
    #expect(presenter.canOffer)
    #expect(presenter.offer(appName: "Citrix Viewer") == true)
    #expect(overlay.cardIsShowing)

    // Turning the setting On withdraws the shown card immediately.
    eligible = false
    presenter.reconcile()
    #expect(!overlay.cardIsShowing)
  }

  @Test("stop cancels pending card without spending allowance and clears shown card")
  func stopOnRecordingStart() throws {
    let overlay = FakeOverlay()
    overlay.defersResult = true
    let defaults = try makeDefaults()
    let presenter = RemoteDesktopDiscoveryPresenter(
      overlay: overlay, isEligibleSettingState: { true }, openSettings: {}, defaults: defaults,
      log: { _ in })

    #expect(presenter.offer(appName: "Citrix Viewer") == true)
    presenter.stop()
    overlay.releaseDeferredResult()
    #expect(!overlay.cardIsShowing)
    #expect(presenter.canOffer)

    overlay.defersResult = false
    #expect(presenter.offer(appName: "Citrix Viewer") == true)
    #expect(overlay.cardIsShowing)
    presenter.stop()
    #expect(!overlay.cardIsShowing)
    #expect(!presenter.canOffer)
  }

  @Test("Parsec and Jump Desktop Web are recognized third-party remote desktop clients")
  func telemetryRemoteDesktopCatalogAdditions() {
    #expect(SelectionAcquisition.isThirdPartyRemoteDesktop("tv.parsec.www"))
    #expect(SelectionAcquisition.isThirdPartyRemoteDesktop("com.p5sys.jump.mac.viewer.web"))
    #expect(!SelectionAcquisition.isThirdPartyRemoteDesktop("com.apple.ScreenSharing"))
    #expect(!SelectionAcquisition.isThirdPartyRemoteDesktop("com.apple.ScreenContinuity"))
  }

  @Test("overlay reducer replaces processing in one transition, protects other occupants, and blocks features")
  func reducerAdmissionAndPriority() throws {
    var reducer = OverlayReducer()
    let model = RemoteDesktopDiscoveryCardModel(appName: "Parsec")

    // Active warning or another feature card refuses the discovery card.
    _ = reducer.reduce(.pipeline(.warning(reason: .polishFailed)))
    #expect(reducer.reduce(.remoteDesktopDiscovery(model)) == .noChange)

    // Completing take's `.processing` pill is replaced in a single transition and returns
    // `pipelineIntent` to `.hidden`.
    _ = reducer.reduce(.pipeline(.processing(phase: .transcribing)))
    let fromProcessing = reducer.reduce(.remoteDesktopDiscovery(model))
    let shown = try #require(fromProcessing.presentation)
    #expect(shown.content == .remoteDesktopDiscovery(model))
    #expect(shown.expiry == .after(seconds: 3, hover: .restartFull))
    #expect(shown.requestedWidth == .fixed(320))
    #expect(reducer.state.pipelineIntent == .hidden)
    #expect(!reducer.state.featureSlotIsAvailable)

    // Hover pauses the 3s dwell; leaving restarts it; expiry firing clears the slot.
    let hovered = reducer.reduce(.hoverChanged(shown.id, true))
    #expect(hovered.expiryCommand == .cancel)
    let unhovered = reducer.reduce(.hoverChanged(shown.id, false))
    #expect(unhovered.expiryCommand == .arm(id: shown.id, seconds: 3, target: .presentation))
    let expired = reducer.reduce(.expiryFired(shown.id))
    #expect(expired.presentation == nil)
    #expect(reducer.state.current == nil)
    #expect(reducer.state.featureSlotIsAvailable)

    // Re-admit to verify another feature card cannot displace an active discovery card.
    #expect(reducer.reduce(.remoteDesktopDiscovery(model)).presentation != nil)
    #expect(reducer.reduce(.bluetoothAwareness(deviceName: nil)) == .noChange)

    // Existing Bluetooth card is protected too.
    _ = reducer.reduce(.pipeline(.hidden))
    #expect(reducer.reduce(.bluetoothAwareness(deviceName: nil)).presentation != nil)
    #expect(reducer.reduce(.remoteDesktopDiscovery(model)) == .noChange)
  }

  @Test("PipelineStateChangeHandler offers discovery card only when eligible and no disclosure scheduled")
  func stateChangeHandlerRouting() {
    var shownIntents: [OverlayIntent] = []
    var offeredApps: [String] = []
    var acceptDiscovery = true

    let handler = PipelineStateChangeHandler(
      showOverlay: { shownIntents.append($0) },
      cancelPendingWarning: {},
      schedulePolishFailedWarning: { _ in },
      refreshCompletedTranscript: { _, _ in },
      reportDictationCompleted: { _ in },
      reportPipelineFailed: { _ in },
      scheduleHistorySaveFailedWarning: { _ in },
      presentRemoteDesktopDiscovery: { appName in
        offeredApps.append(appName)
        return acceptDiscovery
      }
    )

    // 1. Eligible remote copy with no disclosure -> discovery card takes the slot, compact pill skipped.
    handler.handle(
      to: DummyState(activity: .complete),
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: makeTranscript(),
      historySaved: true,
      historySaveReason: nil,
      remoteDesktopDiscoveryAppName: "Citrix Viewer"
    )
    #expect(offeredApps == ["Citrix Viewer"])
    #expect(shownIntents.isEmpty)

    // 2. When discovery card is suppressed/refused -> falls back to compact remote clipboard pill.
    acceptDiscovery = false
    handler.handle(
      to: DummyState(activity: .complete),
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: makeTranscript(),
      historySaved: true,
      historySaveReason: nil,
      remoteDesktopDiscoveryAppName: "Citrix Viewer"
    )
    #expect(offeredApps == ["Citrix Viewer", "Citrix Viewer"])
    #expect(shownIntents == [.remoteClipboardFallback])

    // 3. When a data-loss disclosure is scheduled (history save failed) -> skips discovery card.
    acceptDiscovery = true
    shownIntents.removeAll()
    offeredApps.removeAll()
    handler.handle(
      to: DummyState(activity: .complete),
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: makeTranscript(),
      historySaved: false,
      historySaveReason: "Disk full",
      remoteDesktopDiscoveryAppName: "Citrix Viewer"
    )
    #expect(offeredApps.isEmpty)
    #expect(shownIntents == [.remoteClipboardFallback])

    // 4. Non-eligible take (nil discovery app name, e.g. opt-in mode already on) -> compact pill.
    shownIntents.removeAll()
    handler.handle(
      to: DummyState(activity: .complete),
      pipelineOverlayIntent: .hidden,
      lastPolishNotice: nil,
      currentTranscript: makeTranscript(),
      historySaved: true,
      historySaveReason: nil,
      remoteDesktopDiscoveryAppName: nil
    )
    #expect(offeredApps.isEmpty)
    #expect(shownIntents == [.remoteClipboardFallback])
  }

  private final class RefusingHost: OverlayWindowHosting {
    var accepts = true
    private(set) var presentCount = 0
    private(set) var hideCount = 0

    @discardableResult
    func present(
      _ view: NSView, width: OverlayWidth, fixedHeight: CGFloat?, isFresh: Bool,
      position: OverlayPillPosition
    ) -> Bool {
      presentCount += 1
      return accepts
    }

    func hide() { hideCount += 1 }
    func resizeCurrentPresentation(to size: CGSize) {}
    func repositionForActiveSpaceChange() {}
  }

  private func makeDeferredDirector(
    host: RefusingHost,
    announcements: @escaping @MainActor (OverlayAnnouncement) -> Void = { _ in }
  ) -> (OverlayDirector, () -> Void) {
    _ = NSApplication.shared
    var queued: [() -> Void] = []
    let director = OverlayDirector(
      host: host,
      scheduler: .manual { _ in },
      announce: announcements,
      livePreview: .disabled,
      grantAccessibility: {},
      openMicrophoneSettings: {},
      openMicrophoneHelp: {},
      advisoryHint: { _ in nil },
      selections: { .shipped },
      firstRenderSchedule: { queued.append($0) })
    let flush: () -> Void = {
      while !queued.isEmpty {
        queued.removeFirst()()
      }
    }
    return (director, flush)
  }

  @Test("real OverlayDirector: deferred host refusal restores compact pill, explicit dismiss stays empty")
  func realDirectorRefusalVsExplicitDismiss() throws {
    // 1. Deferred host refusal -> restores compact pill once and preserves launch allowance.
    let host1 = RefusingHost()
    host1.accepts = false
    let (director1, flush1) = makeDeferredDirector(host: host1)
    let defaults1 = try makeDefaults()
    let presenter1 = RemoteDesktopDiscoveryPresenter(
      overlay: director1, isEligibleSettingState: { true }, openSettings: {}, defaults: defaults1,
      log: { _ in })

    var fallbackCount1 = 0
    #expect(
      presenter1.offer(
        appName: "Citrix Viewer",
        fallbackToCompactNotice: {
          fallbackCount1 += 1
          host1.accepts = true
          director1.present(.remoteClipboardFallback)
        }) == true)
    flush1()
    #expect(fallbackCount1 == 1)
    #expect(presenter1.canOffer)
    if case .notice(let notice)? = director1.renderModel.state.presentation?.content {
      #expect(notice.text == DictationNarrator.remoteCopiedText)
    } else {
      Issue.record("expected compact remoteClipboardFallback notice after deferred host refusal")
    }

    // 2. Explicit `dismissCurrent(.silent)` while queued -> stays empty, never reopens compact pill.
    let host2 = RefusingHost()
    let (director2, flush2) = makeDeferredDirector(host: host2)
    let defaults2 = try makeDefaults()
    let presenter2 = RemoteDesktopDiscoveryPresenter(
      overlay: director2, isEligibleSettingState: { true }, openSettings: {}, defaults: defaults2,
      log: { _ in })

    var fallbackCount2 = 0
    #expect(
      presenter2.offer(
        appName: "Citrix Viewer",
        fallbackToCompactNotice: {
          fallbackCount2 += 1
          director2.present(.remoteClipboardFallback)
        }) == true)
    director2.dismissCurrent(.silent)
    flush2()
    #expect(fallbackCount2 == 0)
    #expect(director2.renderModel.state.presentation == nil)
    #expect(presenter2.canOffer)
  }

  @Test("real OverlayDirector: deferred pre-render ineligibility rolls back unrendered and unannounced")
  func realDirectorPreRenderIneligibility() throws {
    let host = RefusingHost()
    var announcements: [OverlayAnnouncement] = []
    let (director, flush) = makeDeferredDirector(
      host: host, announcements: { announcements.append($0) })
    let defaults = try makeDefaults()
    var eligible = true
    let presenter = RemoteDesktopDiscoveryPresenter(
      overlay: director, isEligibleSettingState: { eligible }, openSettings: {}, defaults: defaults,
      log: { _ in })

    var fallbackCount = 0
    #expect(
      presenter.offer(
        appName: "Parsec",
        fallbackToCompactNotice: { fallbackCount += 1 }) == true)
    // Flip eligibility without calling `reconcile()` before the deferred first render fires.
    eligible = false
    flush()
    #expect(host.presentCount == 0, "ineligible card must never flash on screen")
    #expect(announcements.isEmpty, "ineligible card must never be spoken to VoiceOver")
    #expect(fallbackCount == 1)
    #expect(director.renderModel.state.presentation == nil)
  }

  @Test("NavigationCoordinator external reveal and destination requests are mutually exclusive in both orders")
  func externalRevealClearsStaleDestination() throws {
    let coordinator = NavigationCoordinator()
    coordinator.request(.aiPolish)
    #expect(coordinator.pendingDestination == .aiPolish)

    // External reveal supersedes a pending destination and leaves page-local reveal untouched.
    coordinator.requestExternalReveal(.remoteDesktopPaste)
    #expect(coordinator.pendingDestination == nil)
    #expect(coordinator.pendingReveal == nil)
    #expect(coordinator.pendingExternalReveal == .remoteDesktopPaste)

    // A newer destination request supersedes a pending external reveal.
    coordinator.request(.history)
    #expect(coordinator.pendingExternalReveal == nil)
    #expect(coordinator.pendingDestination == .history)

    // A newer shared-media handoff also supersedes a pending external reveal.
    coordinator.requestExternalReveal(.remoteDesktopPaste)
    #expect(coordinator.pendingExternalReveal == .remoteDesktopPaste)
    let folder = TestTemporaryDirectory.url
      .appendingPathComponent(UUID().uuidString)
      .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let fixture = folder.appendingPathComponent("sample.m4a")
    try Data([1, 2, 3]).write(to: fixture)
    let transfer = SharedMediaTransfer(root: folder.appendingPathComponent("Inbox"))
    let receiver = folder.appendingPathComponent("App.app")
    let offered = try transfer.offer(fixture, suffix: "m4a", suggestedName: nil, receiver: receiver)
    let claim = try #require(transfer.claim(offered, receiver: receiver))
    #expect(coordinator.requestSharedMedia(claim) == true)
    #expect(coordinator.pendingExternalReveal == nil)
    #expect(coordinator.pendingSharedMedia?.url == claim.url)

    // Competing external reveals (e.g., Choose engine vs Open Settings) share one slot: last wins.
    MeetingSummarySettingsLink.highlightChoice(coordinator)
    #expect(coordinator.pendingExternalReveal == .meetingSummaryEngineChange)
    #expect(coordinator.pendingReveal == nil)
    coordinator.requestExternalReveal(.remoteDesktopPaste)
    #expect(coordinator.pendingExternalReveal == .remoteDesktopPaste)

    coordinator.requestExternalReveal(.remoteDesktopPaste)
    MeetingSummarySettingsLink.highlightChoice(coordinator)
    #expect(coordinator.pendingExternalReveal == .meetingSummaryEngineChange)
  }

  @Test("real OverlayDirector: 3-second expiry clears presenter state immediately without reconcile")
  func realDirectorNaturalExpiryClearsPresenter() throws {
    _ = NSApplication.shared
    let host = RefusingHost()
    var armedExpiry: (delay: TimeInterval, work: OverlayScheduledWork)?
    let director = OverlayDirector(
      host: host,
      scheduler: OverlayScheduler { delay, body in
        let work = OverlayScheduledWork(body: body)
        armedExpiry = (delay, work)
        return work
      },
      announce: { _ in },
      livePreview: .disabled,
      grantAccessibility: {},
      openMicrophoneSettings: {},
      openMicrophoneHelp: {},
      advisoryHint: { _ in nil },
      selections: { .shipped },
      firstRenderSchedule: { $0() })
    let defaults = try makeDefaults()
    let presenter = RemoteDesktopDiscoveryPresenter(
      overlay: director, isEligibleSettingState: { true }, openSettings: {}, defaults: defaults,
      log: { _ in })

    #expect(presenter.offer(appName: "Citrix Viewer") == true)
    #if DEBUG
      #expect(presenter.isShowingForTesting)
    #endif
    let timer = try #require(armedExpiry)
    #expect(timer.delay == 3.0)

    timer.work.fire()
    #expect(director.renderModel.state.presentation == nil)
    #if DEBUG
      #expect(!presenter.isShowingForTesting, "natural expiry must clear current before canOffer/reconcile")
    #endif
    #expect(!presenter.canOffer)
  }
}
