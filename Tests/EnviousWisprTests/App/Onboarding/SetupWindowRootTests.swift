import AppKit
import EnviousWisprCore
import SwiftUI
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprServices

/// #4528 chunk D0: the new Setup shell's screen model and step strip.
///
/// **Product Outcome.** When this fails, the Setup window shows a different step than the flow is
/// on, keeps redrawing a flow after its window closed, or tells VoiceOver the wrong step number.
@MainActor
@Suite(.tags(.productOutcome))
struct SetupWindowRootTests {
  @Test("the screen model mirrors every published change and stops after detach")
  func modelMirrorsUntilDetached() {
    let world = OnboardingCoordinatorTests.World()
    let coordinator = world.coordinator()
    coordinator.begin()
    let model = SetupScreenModel(coordinator: coordinator)
    #expect(model.state.step == .welcome)
    coordinator.send(.next)
    #expect(model.state == coordinator.state && model.state.step == .language)
    model.detach()
    #expect(coordinator.onChange == nil, "the model left its subscription behind")
    coordinator.send(.next)
    #expect(model.state.step == .language, "a detached model kept mirroring")
    #expect(coordinator.state.step == .speechPick, "detaching moved or stopped the flow")
  }

  @Test("leaving and re-entering a step between renders gives the screen a new identity")
  func reentryIsANewScreen() {
    let world = OnboardingCoordinatorTests.World()
    let coordinator = world.coordinator()
    coordinator.begin()
    coordinator.send(.next)
    let model = SetupScreenModel(coordinator: coordinator)
    defer { model.detach() }
    let onLanguage = model.routeEpoch
    coordinator.reset()  // Welcome
    coordinator.send(.next)  // Language again, before any render
    #expect(model.state.step == .language && model.routeEpoch != onLanguage)
  }

  @Test("a pick and its own detail are one screen; every other step change is a new screen")
  func pickAndDetailShareAScreen() {
    let world = OnboardingCoordinatorTests.World()
    let coordinator = world.coordinator()
    coordinator.begin()
    let model = SetupScreenModel(coordinator: coordinator)
    defer { model.detach() }
    coordinator.send(.next)  // Language
    coordinator.send(.chooseLanguage(.locked("en")))
    coordinator.send(.next)  // Speech pick
    #expect(model.state.step == .speechPick)
    let pickScreen = model.screenIdentity
    let pickEpoch = model.routeEpoch
    coordinator.send(.compareSpeech)
    #expect(model.state.step == .speechCompare)
    #expect(model.screenIdentity == pickScreen, "Compare replaced the speech screen")
    #expect(model.routeEpoch != pickEpoch, "the step change must still be its own route")
    coordinator.send(.back)
    #expect(model.state.step == .speechPick && model.screenIdentity == pickScreen)
    for step in OnboardingStep.allCases {
      for other in OnboardingStep.allCases where other != step {
        let paired: Set<Set<OnboardingStep>> = [
          [.speechPick, .speechCompare], [.polishPick, .polishSeeAll],
        ]
        #expect(
          SetupScreenModel.sameScreen(step, other) == paired.contains([step, other]),
          "\(step) and \(other)")
      }
    }
  }

  @Test("the step strip follows the mockup's six steps and hides on Welcome, Film and done")
  func stripIndexMatchesMockup() {
    let expected: [OnboardingStep: Int?] = [
      .welcome: nil, .language: 0, .speechPick: 1, .speechCompare: 1, .polishIntro: 2,
      .polishPick: 2, .polishSeeAll: 2, .downloads: 2, .permissions: 3, .key: 4,
      .gettingReady: 5, .practice: 5, .film: nil, .done: nil,
    ]
    #expect(Set(expected.keys) == Set(OnboardingStep.allCases), "a step has no strip position")
    for step in OnboardingStep.allCases {
      #expect(SetupStepStrip.index(of: step) == expected[step] ?? nil, "\(step)")
    }
  }

  @Test("Reduce Motion removes the Setup screen animation")
  func reduceMotionPath() {
    #expect(SetupWindowRoot.screenAnimation(reduceMotion: true) == nil)
    #expect(SetupWindowRoot.screenAnimation(reduceMotion: false) == DesignMotion.firstRunScreenIn)
  }

  @Test("only the current route's mounted real screen, in a visible window, reports a presentation")
  func presentationNeedsAMountedCurrentScreenInAVisibleWindow() {
    let world = OnboardingCoordinatorTests.World()
    let coordinator = world.coordinator()
    coordinator.begin()
    let model = SetupScreenModel(coordinator: coordinator)
    defer { model.detach() }
    var reported: [OnboardingStep] = []
    model.onPresented = { step, _ in reported.append(step) }
    model.screenMounted(.welcome, epoch: model.routeEpoch)  // mounted, window not yet visible
    #expect(reported.isEmpty)
    model.setWindowVisible(true)
    #expect(reported == [.welcome])
    // Collapsed transitions: Language then Welcome then Language again before any render.
    let staleEpoch = model.routeEpoch
    coordinator.send(.next)
    coordinator.send(.back)
    coordinator.send(.next)
    #expect(reported == [.welcome], "a step nobody saw was reported")
    model.screenMounted(.language, epoch: staleEpoch)  // an old route's screen
    #expect(reported == [.welcome], "a stale route reported")
    model.screenMounted(.language, epoch: model.routeEpoch)
    #expect(reported == [.welcome, .language])
    // Hidden window: a mount reports nothing.
    model.setWindowVisible(false)
    coordinator.send(.back)
    model.screenMounted(.welcome, epoch: model.routeEpoch)
    #expect(reported == [.welcome, .language])
  }

  @Test("Welcome and Language under Reduce Motion: rows stay visible when it is turned off")
  func realScreensUnderReduceMotion() throws {
    _ = NSApplication.shared
    let world = OnboardingCoordinatorTests.World()
    let coordinator = world.coordinator()
    coordinator.begin()
    let model = SetupScreenModel(coordinator: coordinator)
    defer { model.detach() }
    let folder = RepoRoot.url.appending(path: "build/design-render")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let host = Self.host(SetupWindowRoot(model: model), reduceMotion: true)
    let still = try Self.png(host)
    try still.write(to: folder.appending(path: "setup-welcome-reduce-motion.png"))
    let rowsBefore = try Self.rowsBand(host)
    // Reduce Motion turned off with the screen still mounted: its rows must not vanish. Only the
    // rows band is compared; the lips above it resume moving, which is correct.
    host.rootView = AnyView(
      SetupWindowRoot(model: model).environment(\.overlayReduceMotionOverride, false))
    _ = try Self.png(host)
    #expect(
      try Self.rowsBand(host) == rowsBefore, "turning Reduce Motion off hid or moved the rows")
    coordinator.send(.next)
    let language = Self.host(SetupWindowRoot(model: model), reduceMotion: true)
    try Self.png(language).write(to: folder.appending(path: "setup-language-reduce-motion.png"))
  }

  @Test("Speech pick and Compare render all their content under Reduce Motion")
  func speechScreensUnderReduceMotion() throws {
    _ = NSApplication.shared
    let world = OnboardingCoordinatorTests.World()
    world.recommended = OnboardingRecommended(
      speech: .whisper, polish: "eg1.mini", rulesVersion: "r")
    let coordinator = world.coordinator()
    coordinator.begin()
    coordinator.send(.next)
    coordinator.send(.chooseLanguage(.locked("ja")))
    coordinator.send(.next)
    let model = SetupScreenModel(coordinator: coordinator)
    defer { model.detach() }
    let folder = RepoRoot.url.appending(path: "build/design-render")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Self.png(Self.host(SetupWindowRoot(model: model), reduceMotion: true))
      .write(to: folder.appending(path: "setup-speech-pick-reduce-motion.png"))
    coordinator.send(.compareSpeech)
    try Self.png(Self.host(SetupWindowRoot(model: model), reduceMotion: true))
      .write(to: folder.appending(path: "setup-speech-compare-reduce-motion.png"))
  }

  // MARK: - #5444 short screen

  /// Setup's normal frame: what a plain titled window gets around the Setup content.
  private static var normalFrame: NSRect {
    NSWindow.frameRect(
      forContentRect: NSRect(
        x: 0, y: 0, width: SetupLayout.windowWidth, height: SetupLayout.contentHeight),
      styleMask: [.titled, .closable])
  }

  /// Opens Setup through the real presenter over a visible area `shortBy` points shorter than the
  /// normal frame. The area sits inside the host's real screen (AppKit refits a window to its real
  /// screen when it is shown) with a nonzero origin.
  private static func openShort(_ coordinator: OnboardingCoordinator, shortBy: CGFloat) throws
    -> (presenter: SetupWindowPresenter, window: NSWindow, visible: NSRect)
  {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.main).visibleFrame
    let visible = NSRect(
      x: screen.minX + 20, y: screen.minY + 10, width: min(screen.width - 40, 1200),
      height: min(normalFrame.height - shortBy, screen.height - 10))
    let presenter = SetupWindowPresenter()
    presenter.isOnScreen = { $0.isVisible }
    presenter.visibleFrame = { _ in visible }
    presenter.show(coordinator: coordinator, telemetry: nil)
    let window = try #require(NSApp.windows.first { $0.title == "Setup" && $0.isVisible })
    DesignPageCaptures.settle(try #require(window.contentView), window)
    return (presenter, window, visible)
  }

  /// How far below its top the page scroll is, and the most it can scroll.
  private static func offsets(_ scroll: NSScrollView) -> (now: CGFloat, most: CGFloat) {
    guard let document = scroll.documentView else { return (0, 0) }
    let most = max(0, document.frame.height - scroll.contentView.bounds.height)
    let y = scroll.contentView.bounds.origin.y
    return (document.isFlipped ? y : most - y, most)
  }

  private static func scrollToEnd(_ scroll: NSScrollView, in window: NSWindow) {
    scroll.contentView.scroll(
      to: NSPoint(x: 0, y: scroll.documentView?.isFlipped == true ? offsets(scroll).most : 0))
    scroll.reflectScrolledClipView(scroll.contentView)
    DesignPageCaptures.settle(window.contentView ?? scroll, window)
  }

  @Test("on a short screen Setup fits its visible area; Set up dictation scrolls into reach and works")
  func shortScreenFitsAndTheButtonWorks() throws {
    let world = OnboardingCoordinatorTests.World()
    let coordinator = world.coordinator()
    coordinator.begin()
    let (presenter, window, visible) = try Self.openShort(coordinator, shortBy: 93)
    defer { presenter.dismiss() }
    #expect(visible.contains(window.frame), "window \(window.frame) is not inside \(visible)")
    let content = try #require(window.contentView)
    let scroll = try #require(DesignPageCaptures.pageScrollView(in: content), "no page scroll")
    #expect(Self.offsets(scroll).most > 0 && Self.offsets(scroll).now == 0)
    Self.scrollToEnd(scroll, in: window)
    #expect(Self.offsets(scroll).now == Self.offsets(scroll).most, "the page did not reach its end")
    // The footer is the button, a gap, then the links row at the bottom of the viewport.
    let viewport = scroll.convert(scroll.bounds, to: nil)
    let height = SetupMetrics.linksHeight + DesignSpacing.xxl + SetupMetrics.buttonHeight / 2
    let button = NSPoint(x: viewport.midX, y: viewport.minY + height)
    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      let event = try #require(
        NSEvent.mouseEvent(
          with: type, location: button, modifierFlags: [], timestamp: 0,
          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
          pressure: 1))
      window.sendEvent(event)
    }
    #expect(coordinator.state.step == .language, "Set up dictation did not open Language")
  }

  @Test("Setup keeps its full content height at the normal frame and gives up one point under it")
  func contentHeightBoundary() {
    let chrome = Self.normalFrame.height - SetupLayout.contentHeight
    func height(_ visible: CGFloat?) -> CGFloat {
      SetupWindowPresenter.contentHeight(
        in: visible.map { NSRect(x: 0, y: 0, width: 800, height: $0) }, titlebarHeight: chrome)
    }
    #expect(height(Self.normalFrame.height) == SetupLayout.contentHeight)
    #expect(height(Self.normalFrame.height - 1) == SetupLayout.contentHeight - 1)
    #expect(height(nil) == SetupLayout.contentHeight)
  }

  @Test("Compare starts at the top of the page even though Speech pick is the same view")
  func compareStartsAtTheTop() throws {
    let world = OnboardingCoordinatorTests.World()
    world.recommended = OnboardingRecommended(
      speech: .whisper, polish: "eg1.mini", rulesVersion: "r")
    let coordinator = world.coordinator()
    coordinator.begin()
    coordinator.send(.next)
    coordinator.send(.chooseLanguage(.locked("ja")))
    coordinator.send(.next)
    let (presenter, window, _) = try Self.openShort(coordinator, shortBy: 93)
    defer { presenter.dismiss() }
    let content = try #require(window.contentView)
    let model = try #require(presenter.screenModel)
    let pick = model.screenIdentity
    let scroll = try #require(DesignPageCaptures.pageScrollView(in: content))
    Self.scrollToEnd(scroll, in: window)
    #expect(Self.offsets(scroll).now > 0)
    coordinator.send(.compareSpeech)
    DesignPageCaptures.settle(content, window)
    let after = try #require(DesignPageCaptures.pageScrollView(in: content))
    #expect(model.state.step == .speechCompare && model.screenIdentity == pick)
    #expect(Self.offsets(after).now == 0, "Compare opened part way down the page")
  }

  @Test("Getting ready keeps its own single page scroll on a short screen")
  func gettingReadyKeepsOneScroll() throws {
    let coordinator = try OnboardingCoordinatorTests.atGettingReady(
      OnboardingCoordinatorTests.World())
    let (presenter, window, _) = try Self.openShort(coordinator, shortBy: 93)
    defer { presenter.dismiss() }
    var scrolls: [NSScrollView] = []
    func walk(_ view: NSView) {
      if let scroll = view as? NSScrollView, scroll.frame.height > window.frame.height / 2 {
        scrolls.append(scroll)
      }
      view.subviews.forEach(walk)
    }
    walk(try #require(window.contentView))
    #expect(coordinator.state.step == .gettingReady && scrolls.count == 1)
  }

  private static func host(_ view: some View, reduceMotion: Bool) -> NSHostingView<AnyView> {
    let size = CGSize(width: SetupLayout.windowWidth, height: SetupLayout.contentHeight)
    let host = NSHostingView(
      rootView: AnyView(view.environment(\.overlayReduceMotionOverride, reduceMotion)))
    host.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    return host
  }

  /// The pixels of the Welcome rows band (45 to 85 percent of the height), below the lips.
  private static func rowsBand(_ host: NSHostingView<AnyView>) throws -> Data {
    host.layoutSubtreeIfNeeded()
    host.window?.displayIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    let image = try #require(rep.cgImage)
    let band = CGRect(
      x: 0, y: Double(image.height) * 0.45, width: Double(image.width),
      height: Double(image.height) * 0.4)
    let cropped = try #require(image.cropping(to: band))
    return try #require(cropped.dataProvider?.data as Data?)
  }

  private static func png(_ host: NSHostingView<AnyView>) throws -> Data {
    host.layoutSubtreeIfNeeded()
    host.window?.displayIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    return try #require(rep.representation(using: .png, properties: [:]))
  }

  @Test("the speech draft lives only on Speech pick/Compare and never becomes a choice by itself")
  func speechDraftLifetime() {
    let world = OnboardingCoordinatorTests.World()
    let coordinator = world.coordinator()
    coordinator.begin()
    let model = SetupScreenModel(coordinator: coordinator)
    defer { model.detach() }
    model.setSpeechDraft(.whisper)
    #expect(model.speechDraft == nil, "a draft was taken off the speech screens")
    coordinator.send(.next)
    coordinator.send(.chooseLanguage(.locked("de")))
    coordinator.send(.next)  // Speech pick
    model.setSpeechDraft(.whisper)
    coordinator.send(.compareSpeech)
    #expect(model.speechDraft == .whisper, "Compare lost the pending pick")
    coordinator.send(.back)  // Recommended options
    #expect(model.speechDraft == .whisper && coordinator.state.choices.speech == nil)
    coordinator.send(.back)  // Language
    #expect(model.speechDraft == nil, "the draft outlived the speech screens")
    coordinator.send(.next)
    model.setSpeechDraft(.whisper)
    coordinator.reset()
    #expect(model.speechDraft == nil, "the draft outlived a reset")
  }

  // MARK: AI polish (D3a, plan M77)

  /// A world whose advice follows a switchable Apple Intelligence state, as the live owner does.
  private static func polishWorld(afm: AppleIntelligenceSetupState = .available) throws -> (
    OnboardingCoordinatorTests.World, () -> AppleIntelligenceSetupState,
    (AppleIntelligenceSetupState) -> Void
  ) {
    let world = OnboardingCoordinatorTests.World()
    let box = AFMBox(afm)
    world.advice = { language in
      SetupPolishTests.held(memory: 16, afm: box.value, language: language ?? .auto)
    }
    world.recommended = SetupPolishTests.held(memory: 16, afm: afm)
    return (world, { box.value }, { box.value = $0 })
  }

  private final class AFMBox {
    var value: AppleIntelligenceSetupState
    init(_ value: AppleIntelligenceSetupState) { self.value = value }
  }

  /// Welcome to AI polish pick with English and Parakeet.
  private static func toPolishPick(_ coordinator: OnboardingCoordinator) {
    coordinator.begin()
    coordinator.send(.next)
    coordinator.send(.chooseLanguage(.locked("en")))
    coordinator.send(.next)
    coordinator.send(.chooseSpeech(.parakeet))  // Polish intro
    coordinator.send(.next)  // AI polish pick
  }

  @Test("entering AI polish re-reads the advice; an Apple Intelligence change re-forms the cards")
  func polishAdviceRefreshPoints() throws {
    let (world, _, setAFM) = try Self.polishWorld(afm: .unavailable)
    let coordinator = world.coordinator()
    coordinator.begin()
    coordinator.send(.next)
    coordinator.send(.chooseLanguage(.locked("en")))
    coordinator.send(.next)
    coordinator.send(.chooseSpeech(.parakeet))
    setAFM(.available)  // changed before polish: entry must read it
    coordinator.send(.next)
    #expect(
      coordinator.state.recommended.polishCards.map(\.model) == ["appleIntelligence", "eg1.mini"])
    // Off the polish screens, an Apple Intelligence change does not touch the held advice.
    coordinator.send(.seeAllPolish)
    setAFM(.turnedOff)
    coordinator.refreshReadiness()
    #expect(coordinator.state.recommended.appleIntelligence == .turnedOff)
    #expect(coordinator.state.recommended.polishCards.map(\.model) == ["eg1.mini", "eg1.full"])
    #expect(coordinator.state.choices.polish == nil, "a refresh wrote a pick")
    // Same state again: no new read replaces the advice.
    let held = coordinator.state.recommended
    coordinator.refreshReadiness()
    #expect(coordinator.state.recommended == held)
  }

  @Test("the polish draft lives on pick and See all only, and never commits or downloads by itself")
  func polishDraftLifetime() throws {
    let (world, _, setAFM) = try Self.polishWorld()
    let coordinator = world.coordinator()
    let model = SetupScreenModel(coordinator: coordinator)
    defer { model.detach() }
    coordinator.begin()
    model.setPolishDraft("eg1.full")
    #expect(model.polishDraft == nil, "a draft was taken off the polish screens")
    Self.toPolishPick(coordinator)
    let logBefore = world.log
    model.setPolishDraft("appleIntelligence")
    #expect(model.polishDraft == "appleIntelligence")
    model.setPolishDraft("eg1.huge")
    #expect(model.polishDraft == "appleIntelligence", "an unknown model became the draft")
    coordinator.send(.seeAllPolish)
    #expect(model.polishDraft == "appleIntelligence", "See all lost the pending pick")
    coordinator.send(.back)
    #expect(model.polishDraft == "appleIntelligence")
    let added = world.log.dropFirst(logBefore.count)
    #expect(coordinator.state.choices.polish == nil, "a click committed a pick")
    #expect(
      !added.contains {
        $0.hasPrefix("requestPolish") || $0.hasPrefix("selectPolish") || $0.hasPrefix("writePolish")
      },
      "a click wrote or started something: \(added)")
    // Apple Intelligence stops being available on screen: the draft is dropped, never kept.
    setAFM(.unavailable)
    coordinator.refreshReadiness()
    #expect(model.polishDraft == nil, "a draft for an unavailable model survived")
    model.setPolishDraft("appleIntelligence")
    #expect(model.polishDraft == nil, "an unavailable model was accepted as the draft")
    model.setPolishDraft("eg1.full")
    coordinator.send(.back)  // Polish intro
    #expect(model.polishDraft == nil, "the draft outlived the polish screens")
  }

  @Test("Continue commits exactly the shown model once; Skip stores off with no polish download")
  func polishCommitAndSkip() throws {
    let (world, _, _) = try Self.polishWorld()
    let coordinator = world.coordinator()
    let model = SetupScreenModel(coordinator: coordinator)
    defer { model.detach() }
    Self.toPolishPick(coordinator)
    model.setPolishDraft("appleIntelligence")
    let shown = SetupPolish.pickDisplayed(
      draft: model.polishDraft, committed: coordinator.state.choices.polish,
      recommended: coordinator.state.recommended, language: coordinator.state.choices.languageMode)
    #expect(shown == "appleIntelligence")
    model.send(.choosePolish(shown))
    #expect(coordinator.state.step == .downloads && coordinator.state.choices.polish == shown)
    coordinator.send(.back)  // AI polish pick again, with the committed pick shown
    #expect(
      SetupPolish.pickDisplayed(
        draft: model.polishDraft, committed: coordinator.state.choices.polish,
        recommended: coordinator.state.recommended, language: .locked("en")) == "appleIntelligence")
    let logBefore = world.log.count
    model.send(.skipPolish)
    #expect(coordinator.state.choices.polish == OnboardingChoices.polishOff)
    let after = world.log.dropFirst(logBefore)
    #expect(
      !after.contains { $0.hasPrefix("requestPolish") }, "Skip started a polish download: \(after)")
  }

  /// A cloud panel over inert owners: nothing is saved, checked or listed.
  static func inertCloudPanel() -> SetupCloudPanelModel {
    SetupCloudPanelModel(
      inputs: .init(
        hydrate: { _ in nil }, check: { _, _, _ in .retry }, isCurrent: { _, _ in false },
        canChoose: { _, _, _ in false }, list: { nil }))
  }

  private final class PanelCount {
    var made: [SetupCloudPanelModel] = []
  }

  @Test(
    "See all's Cloud tab needs the panel factory, keeps one panel across tab switches, opens on a committed cloud pick and drops the panel when See all is left"
  )
  func seeAllCloudTab() throws {
    let (world, _, _) = try Self.polishWorld()
    let coordinator = world.coordinator()
    let model = SetupScreenModel(coordinator: coordinator)
    defer { model.detach() }
    Self.toPolishPick(coordinator)
    coordinator.send(.seeAllPolish)
    model.showSeeAllTab(.cloud)
    #expect(model.seeAllTab == .mac && model.cloudPanel == nil, "a Cloud tab showed with no panel")

    let count = PanelCount()
    model.sources.makeCloudPanel = { _ in
      let panel = Self.inertCloudPanel()
      count.made.append(panel)
      return panel
    }
    model.showSeeAllTab(.cloud)
    let first = try #require(model.cloudPanel)
    #expect(model.seeAllTab == .cloud)
    model.showSeeAllTab(.mac)
    model.showSeeAllTab(.cloud)
    #expect(model.cloudPanel === first && count.made.count == 1, "a tab switch replaced the panel")

    // Choose (the panel's onChoose) commits the cloud pick and leaves See all.
    model.send(.chooseCloud(.openAI, model: "gpt-4.1-mini"))
    #expect(coordinator.state.choices.polish == OnboardingChoices.polishCloud)
    #expect(coordinator.state.step != .polishSeeAll)
    #expect(model.cloudPanel == nil && model.seeAllTab == .mac, "the panel outlived See all")
    model.showSeeAllTab(.cloud)
    #expect(model.cloudPanel == nil, "a panel was made off See all")

    // Back on See all with cloud committed: it opens on Cloud with a fresh panel.
    while coordinator.state.step != .polishPick, coordinator.state.step != .polishSeeAll {
      let before = coordinator.state.step
      coordinator.send(.back)
      if coordinator.state.step == before { break }
    }
    if coordinator.state.step == .polishPick { coordinator.send(.seeAllPolish) }
    #expect(coordinator.state.step == .polishSeeAll)
    #expect(model.seeAllTab == .cloud && model.cloudPanel != nil && model.cloudPanel !== first)
    #expect(count.made.count == 2)
  }

  private final class Leaves {
    var log: [LLMProvider?] = []
  }

  @Test(
    "a fresh screen model over a restored See all with a cloud pick opens Cloud once sources arrive; leaving See all disposes the panel once"
  )
  func restoredSeeAllOpensCloudAndDisposes() throws {
    let (world, _, _) = try Self.polishWorld()
    let coordinator = world.coordinator()
    Self.toPolishPick(coordinator)
    coordinator.send(.seeAllPolish)
    coordinator.send(.chooseCloud(.claude, model: "claude-sonnet"))
    coordinator.send(.back)
    if coordinator.state.step == .polishPick { coordinator.send(.seeAllPolish) }
    #expect(coordinator.state.step == .polishSeeAll)

    // Setup closed and reopened: a new screen model over the same flow.
    let model = SetupScreenModel(coordinator: coordinator)
    defer { model.detach() }
    #expect(model.seeAllTab == .mac && model.cloudPanel == nil)  // no factory yet
    let leaves = Leaves()
    var sources = SetupScreenSources()
    sources.makeCloudPanel = { provider in
      SetupCloudPanelModel(
        inputs: .init(
          hydrate: { _ in nil }, check: { _, _, _ in .retry }, isCurrent: { _, _ in false },
          canChoose: { _, _, _ in false }, list: { nil }, leave: { leaves.log.append($0) }),
        provider: provider)
    }
    model.sources = sources
    #expect(model.seeAllTab == .cloud && model.cloudPanel != nil, "the committed cloud pick reopened on Mac")

    #expect(model.cloudPanel?.provider == .claude)
    #expect(leaves.log.isEmpty)
    model.cloudPanel?.provider = .gemini  // switching provider leaves the old one
    #expect(leaves.log == [.claude])
    coordinator.send(.back)  // AI polish pick: See all is left
    #expect(model.cloudPanel == nil)
    #expect(leaves.log == [.claude, nil], "the dropped panel did not leave every provider once")
  }

  @Test(
    "the film keeps its place when its window goes away, but a Restart that left the film never writes the cleared place back"
  )
  func filmPlaybackSurvivesCloseNotRestart() throws {
    _ = NSApplication.shared
    func mountedFilm() throws
      -> (OnboardingCoordinator, SetupScreenModel, SetupFilmPlayback, NSHostingView<AnyView>)
    {
      let world = OnboardingCoordinatorTests.World()
      world.checkpoint = try OnboardingCheckpoint(
        state: .init(step: .film, practiceOutcome: .succeeded), startedAt: .now, savedAt: .now
      ).encoded()
      let coordinator = world.coordinator()
      #expect(coordinator.begin())
      #expect(coordinator.state.step == .film)
      let model = SetupScreenModel(coordinator: coordinator)
      let playback = SetupFilmPlayback()
      model.sources.filmPlayback = playback
      model.setWindowVisible(true)
      let host = Self.host(SetupWindowRoot(model: model), reduceMotion: false)
      host.layoutSubtreeIfNeeded()
      host.window?.displayIfNeeded()
      return (coordinator, model, playback, host)
    }

    // Control: the window's content goes away mid-play, so the film saves its place.
    let (_, closing, saved, closeHost) = try mountedFilm()
    defer { closing.detach() }
    #expect(saved.clock != nil, "the playing film never wrote its clock")
    closeHost.rootView = AnyView(EmptyView())
    closeHost.layoutSubtreeIfNeeded()
    #expect(saved.resumeOnAppear && saved.clock?.isPaused == true, "closing did not hold the place")

    // Restart: the session clears the place, then the flow leaves the film.
    let (coordinator, restarting, cleared, restartHost) = try mountedFilm()
    defer { restarting.detach() }
    cleared.clear()
    coordinator.reset()
    restartHost.layoutSubtreeIfNeeded()
    restartHost.window?.displayIfNeeded()
    #expect(coordinator.state.step != .film)
    #expect(cleared.clock == nil && !cleared.resumeOnAppear, "the outgoing film wrote back the cleared place")
  }

  @Test("Polish intro, pick and See all render all their content under Reduce Motion")
  func polishScreensUnderReduceMotion() throws {
    _ = NSApplication.shared
    let folder = RepoRoot.url.appending(path: "build/design-render")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for afm in [AppleIntelligenceSetupState.available, .turnedOff] {
      let (world, _, _) = try Self.polishWorld(afm: afm)
      let coordinator = world.coordinator()
      coordinator.begin()
      coordinator.send(.next)
      coordinator.send(.chooseLanguage(.locked("en")))
      coordinator.send(.next)
      coordinator.send(.chooseSpeech(.parakeet))
      let model = SetupScreenModel(coordinator: coordinator)
      defer { model.detach() }
      model.sources = SetupScreenSources(
        egOneSizeCatalog: EGOneSizeCatalog(
          facts: try JSONDecoder().decode(
            EGOneSizeFacts.self,
            from: Data(
              contentsOf: RepoRoot.url.appending(
                path: "Sources/EnviousWispr/Resources/eg1-size-facts.json"))),
          downloadBytes: [.full: 3_160_000_000, .mini: 1_450_000_000, .micro: 590_000_000]),
        s1MiniDownloadBytes: 484_219_808, physicalMemoryBytes: 16 << 30)
      if afm == .available {
        try Self.png(Self.host(SetupWindowRoot(model: model), reduceMotion: true))
          .write(to: folder.appending(path: "setup-polish-intro-reduce-motion.png"))
      }
      coordinator.send(.next)
      try Self.png(Self.host(SetupWindowRoot(model: model), reduceMotion: true))
        .write(to: folder.appending(path: "setup-polish-pick-\(afm.rawValue)-reduce-motion.png"))
      coordinator.send(.seeAllPolish)
      try Self.png(Self.host(SetupWindowRoot(model: model), reduceMotion: true))
        .write(to: folder.appending(path: "setup-polish-seeall-\(afm.rawValue)-reduce-motion.png"))
      if afm == .available {
        // With the panel factory: the two tabs, then the Cloud tab's panel and its own footer.
        model.sources.makeCloudPanel = { _ in Self.inertCloudPanel() }
        let mac = try Self.png(Self.host(SetupWindowRoot(model: model), reduceMotion: true))
        try mac.write(to: folder.appending(path: "setup-polish-seeall-tabs-reduce-motion.png"))
        model.showSeeAllTab(.cloud)
        let cloud = try Self.png(Self.host(SetupWindowRoot(model: model), reduceMotion: true))
        try cloud.write(to: folder.appending(path: "setup-polish-seeall-cloud-reduce-motion.png"))
        #expect(cloud != mac, "the Cloud tab did not change the screen")
      }
    }
  }

  @Test("Downloads counts as on screen only while it is the mounted route in a visible window")
  func downloadsVisibilityFollowsTheMountedRouteAndTheWindow() {
    let world = OnboardingCoordinatorTests.World()
    let coordinator = OnboardingRuntimeTests.atDownloads(world)
    let model = SetupScreenModel(coordinator: coordinator)
    defer { model.detach() }
    var calls: [Bool] = []
    model.onDownloadsVisible = { calls.append($0) }
    model.setWindowVisible(true)
    #expect(calls.isEmpty, "Downloads counted before its screen mounted")
    model.screenMounted(.downloads, epoch: model.routeEpoch)
    #expect(calls == [true])
    model.setWindowVisible(false)  // hidden, minimized or covered
    model.setWindowVisible(true)
    #expect(calls == [true, false, true])
    coordinator.send(.next)  // Permissions
    #expect(calls == [true, false, true, false])
    coordinator.send(.back)  // Downloads again, not mounted yet
    #expect(calls == [true, false, true, false])
    model.screenMounted(.downloads, epoch: model.routeEpoch)
    #expect(calls.last == true)
    model.detach()
    #expect(calls.last == false, "detaching left the countdown armed")
  }

  @Test(
    "SetupSession.endVisit finalizes visitEnded before releasing ownsVisit, handles close->quit flush, and suppresses unresolved states"
  )
  func setupSessionEndVisitAndUnresolvedGuards() async {
    final class SignalLatch: @unchecked Sendable {
      private let lock = NSLock()
      private var armed = false
      private var fired = false
      private var waiters: [CheckedContinuation<Bool, Never>] = []

      func arm() {
        lock.withLock {
          armed = true
          fired = false
        }
      }

      func trigger() {
        let toResume: [CheckedContinuation<Bool, Never>] = lock.withLock {
          guard armed, !fired else { return [] }
          fired = true
          let copy = waiters
          waiters.removeAll()
          return copy
        }
        for cont in toResume { cont.resume(returning: true) }
      }

      func wait(timeoutMilliseconds: Int = 2_000) async -> Bool {
        await withCheckedContinuation { cont in
          let already: Bool = lock.withLock {
            if fired { return true }
            waiters.append(cont)
            return false
          }
          if already {
            cont.resume(returning: true)
            return
          }
          DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + .milliseconds(timeoutMilliseconds)
          ) { [weak self] in
            guard let self else { return }
            let timedOut: [CheckedContinuation<Bool, Never>] = self.lock.withLock {
              guard !self.fired else { return [] }
              self.fired = true
              let copy = self.waiters
              self.waiters.removeAll()
              return copy
            }
            for w in timedOut { w.resume(returning: false) }
          }
        }
      }
    }

    let progress = OnboardingProgress()
    var emitted: [(reason: String, mic: String, ax: String)] = []
    progress.onAbandonEmit = { reason, mic, ax in
      emitted.append((reason, mic, ax))
    }
    let recorder = OnboardingTelemetryObserverTests.Recorder()
    let world = OnboardingCoordinatorTests.World()
    func makeSession(permissions: PermissionsService) -> SetupSession {
      SetupSession(progress: progress, permissions: permissions) { sessionRef in
        let coordinator = world.coordinator()
        var observerInputs = recorder.observerInputs()
        observerInputs.visitStart = { progress.isInFlight ? progress.sessionStart : nil }
        observerInputs.visitOwned = { [weak sessionRef] in sessionRef?.ownsVisit ?? false }
        let telemetry = OnboardingTelemetryObserver(inputs: observerInputs)
        var runtimeInputs = OnboardingRuntime.Inputs(
          readObservedFacts: { AnyHashable(0) }, downloadSnapshot: { nil },
          downloadsFinished: { false }, sampleAppleIntelligence: { .available },
          recheckAppleIntelligence: {}, now: { .now },
          sleep: { _ in try? await Task.sleep(for: .seconds(3600)) },
          pollInterval: .seconds(3600))
        runtimeInputs.observeTelemetry = telemetry.attach(to: coordinator)
        let runtime = OnboardingRuntime(
          coordinator: coordinator, facts: OnboardingLiveFacts(), inputs: runtimeInputs)
        return .init(coordinator: coordinator, runtime: runtime, telemetry: telemetry)
      }
    }

    // 1. Unresolved startup (`initialSnapshot: nil`): close emits visitEnded() before releasing
    //    ownsVisit, never blocks @MainActor, and emits "unknown" synchronously on app_quit.
    let startupSem = DispatchSemaphore(value: 0)
    let startupExited = SignalLatch()
    startupExited.arm()
    defer {
      for _ in 0..<4 { startupSem.signal() }
    }
    let unresolvedPermissions = PermissionsService(
      accessibilityReader: {
        _ = startupSem.wait(timeout: .now() + .milliseconds(450))
        startupExited.trigger()
        return true
      },
      microphoneReader: { .authorized },
      initialSnapshot: nil)
    let s1 = makeSession(permissions: unresolvedPermissions)
    _ = s1.begin()
    s1.present()
    s1.components?.coordinator.send(.next)
    s1.components?.coordinator.send(.chooseLanguage(.locked("de")))
    #expect(progress.isInFlight)
    let closeStart = ContinuousClock.now
    s1.stop(reason: "window_closed")
    let closeElapsed = ContinuousClock.now - closeStart
    #expect(!progress.isInFlight)
    #expect(
      closeElapsed < .milliseconds(150),
      "@MainActor stalled for \(closeElapsed) on blocked accessibilityReader")
    // Telemetry observer must have run while ownsVisit was still true.
    #expect(recorder.choices.contains { $0.0.kind == .language && $0.0.value == "de" })
    s1.stop(reason: "app_quit")
    startupSem.signal()
    #expect(await startupExited.wait())
    await s1.settleAbandonTelemetry()
    #expect(emitted.count == 1)
    if let first = emitted.first {
      #expect(first.reason == "window_closed")
      #expect(first.ax == "unknown")
    }

    // 2. Known cache (`initialSnapshot` set -> 0 startup reads): close read itself blocks until
    //    app_quit preempts it, proving quit synchronously flushes cached "denied" before the live
    //    reader (`true` = "granted") is released, with zero late duplicate after draining.
    let closeSem = DispatchSemaphore(value: 0)
    let closeEntered = SignalLatch()
    let closeExited = SignalLatch()
    let closeTimedOut = OSAllocatedUnfairLock(initialState: false)
    let axReads = OSAllocatedUnfairLock(initialState: 0)
    let axReturn = OSAllocatedUnfairLock(initialState: true)
    defer {
      for _ in 0..<6 { closeSem.signal() }
    }
    let closePermissions = PermissionsService(
      accessibilityReader: {
        axReads.withLock { $0 += 1 }
        closeEntered.trigger()
        if closeSem.wait(timeout: .now() + .seconds(5)) == .timedOut {
          closeTimedOut.withLock { $0 = true }
        }
        let result = axReturn.withLock { $0 }
        closeExited.trigger()
        return result
      },
      microphoneReader: { .authorized },
      initialSnapshot: PermissionsService.Snapshot(
        microphoneStatus: .authorized, accessibilityGranted: false))
    #expect(axReads.withLock { $0 } == 0)

    closeEntered.arm()
    closeExited.arm()
    let s2 = makeSession(permissions: closePermissions)
    _ = s2.begin()
    s2.present()
    s2.stop(reason: "window_closed")
    #expect(await closeEntered.wait())
    #expect(axReads.withLock { $0 } == 1)
    s2.stop(reason: "app_quit")
    // Assert quit flush emitted cached "denied" BEFORE releasing the blocked ("granted") reader.
    #expect(emitted.count == 2)
    if emitted.count >= 2 {
      #expect(emitted[1].reason == "window_closed")
      #expect(emitted[1].ax == "denied")
    }
    closeSem.signal()
    #expect(await closeExited.wait())
    await s2.settleAbandonTelemetry()
    #expect(!closeTimedOut.withLock { $0 })
    #expect(emitted.count == 2)

    // 3. Denied AX on non-quit close resolves off-main after close reader finishes, and direct
    //    app_quit emits synchronously without invoking accessibilityReader.
    axReturn.withLock { $0 = false }
    closeExited.arm()
    let s3 = makeSession(permissions: closePermissions)
    _ = s3.begin()
    s3.present()
    s3.stop(reason: "window_closed")
    closeSem.signal()
    #expect(await closeExited.wait())
    await s3.settleAbandonTelemetry()
    #expect(!closeTimedOut.withLock { $0 })
    #expect(emitted.count == 3)
    if emitted.count >= 3 {
      #expect(emitted[2].reason == "window_closed")
      #expect(emitted[2].ax == "denied")
    }

    let readsBeforeQuit = axReads.withLock { $0 }
    let s4 = makeSession(permissions: closePermissions)
    _ = s4.begin()
    s4.present()
    s4.stop(reason: "app_quit")
    #expect(axReads.withLock { $0 } == readsBeforeQuit)
    #expect(emitted.count == 4)
    if emitted.count >= 4 {
      #expect(emitted[3].reason == "app_quit")
    }

    // 4. Real production Practice flags + Permissions screen unresolved state remain non-blocking
    //    and suppress refusal/actionable rows while unresolved.
    let unresolvedSources = SetupPermissionsSources(
      microphone: { nil },
      accessibilityAllowed: { nil },
      dictationKey: { "Right ⌥" },
      actions: .live(closePermissions))
    let flags = SetupPracticeRoute.permissionOffFlags(from: unresolvedSources)
    #expect(flags.microphoneOff == false && flags.accessibilityOff == false)
    let shown = SetupPracticeRoute.displayed(
      SetupPracticeTake(id: "t1", phase: .idle, locked: false, terminal: nil),
      microphoneOff: flags.microphoneOff,
      accessibilityOff: flags.accessibilityOff,
      usable: false,
      attempt: SetupPracticeAttempt(),
      polishOn: false)
    #expect(shown == .preparing)

    let deniedSources = SetupPermissionsSources(
      microphone: { .denied },
      accessibilityAllowed: { false },
      dictationKey: { "Right ⌥" },
      actions: .live(closePermissions))
    let deniedFlags = SetupPracticeRoute.permissionOffFlags(from: deniedSources)
    #expect(deniedFlags.microphoneOff && deniedFlags.accessibilityOff)

    #expect(SetupPermissions.Microphone(nil) == .checking)
    #expect(SetupPermissions.microphoneRow(.checking) == .checking)
    #expect(
      SetupPermissions.accessibilityRow(
        microphone: .allowed, accessibilityAllowed: false, accessibilityResolved: false) == .later)
    #expect(
      SetupPermissions.bothAllowed(.allowed, true, accessibilityResolved: false) == false)
  }
}
