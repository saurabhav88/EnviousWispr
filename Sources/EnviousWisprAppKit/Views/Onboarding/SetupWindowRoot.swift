import AVFoundation
import EnviousWisprCore
import EnviousWisprServices
import Observation
import SwiftUI

/// The new Setup's window content (#4528 chunk D0, plan M74): the coordinator's state rendered
/// through one exhaustive step router. The coordinator is the only navigation authority; this
/// view never moves the flow on its own. First launch, the menu and the Dock open it through
/// SetupSession (D7a); the old onboarding is gone.
struct SetupWindowRoot: View {
  let model: SetupScreenModel
  /// #5444: the content height this window actually has (below the titlebar). Less than
  /// `SetupLayout.contentHeight` only on a short screen, where the page scrolls under the strip.
  var availableHeight: CGFloat = SetupLayout.contentHeight

  @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
  /// Tests and render fixtures inject Reduce Motion here (the same override the lips read).
  @Environment(\.overlayReduceMotionOverride) private var reduceMotionOverride
  private var reduceMotion: Bool { reduceMotionOverride ?? systemReduceMotion }

  /// The screen change: the mockup's entrance, or none under Reduce Motion (the step still changes).
  static func screenAnimation(reduceMotion: Bool) -> Animation? {
    reduceMotion ? nil : DesignMotion.firstRunScreenIn
  }

  var body: some View {
    VStack(spacing: 0) {
      SetupStepStrip(step: model.state.step)
        .overlay(alignment: .trailing) {
          SetupDownloadPill(model: model)
        }
        .frame(height: SetupLayout.stripHeight)
      // One screen at a time (mockup: the old screen leaves at once, the new one slides in). The
      // swap itself runs with no animation: SwiftUI keeps a removed view on screen until every
      // animation of its transaction ends, even with an identity removal, so an animated swap
      // showed the old screen over the new one for a moment (founder 2026-11-13, most visible
      // on Back from the key screen). The new screen plays its own entrance instead.
      ZStack {
        SetupScreenRouter(model: model, short: availableHeight < SetupLayout.contentHeight)
          .modifier(
            SetupScreenEntrance(animation: Self.screenAnimation(reduceMotion: reduceMotion))
          )
          .id(model.screenIdentity)
          .transition(.identity)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .transaction(value: model.screenIdentity) { $0.animation = nil }
    }
    .padding(.horizontal, SetupLayout.contentPadding)
    .padding(.top, SetupLayout.stripTop)
    .padding(.bottom, SetupLayout.contentPadding)
    .frame(width: SetupLayout.windowWidth, height: availableHeight)
    // #5452: quiet Sunlit in light (plain lavender, solid cards; founder 2026-12-17: the
    // sunlight distracts in a window this small); dark keeps obCardBg.
    .sunlitBackground(.page, base: .obCardBg)
    .sunlitSurfaceRoot()
    .sunlitQuiet()
    .foregroundStyle(Color.obTextPrimary)
  }
}

/// Window measurements from the source-of-truth mockup (`[data-ui="content"]`: 460 wide, 734
/// tall, 28 padding; the step strip sits 8 from the top in a 16-high row).
enum SetupLayout {
  static let windowWidth: CGFloat = 460
  static let contentHeight: CGFloat = 734
  static let contentPadding: CGFloat = 28
  static let stripTop: CGFloat = 8
  static let stripHeight: CGFloat = 16
  /// The room a screen has under the strip at the design height (#5444): what a screen is laid
  /// out for, and the height a short window's scroll gives it.
  static var screenAreaHeight: CGFloat {
    contentHeight - stripTop - stripHeight - contentPadding
  }
  static let segmentWidth: CGFloat = 24
  static let segmentHeight: CGFloat = 4
  static let segmentGap: CGFloat = 4
}

/// The mockup's screen entrance (`obIn`): a 16-point slide from the right with a fade, played by
/// the new screen itself when it appears (a fresh `id` gives it fresh state). nil (Reduce Motion)
/// shows it in place at once.
struct SetupScreenEntrance: ViewModifier {
  let animation: Animation?
  @State private var shown = false

  func body(content: Content) -> some View {
    let visible = shown || animation == nil
    content
      .opacity(visible ? 1 : 0)
      .offset(x: visible ? 0 : SetupScreenEntrance.slide)
      .onAppear {
        // Shown for good either way, so turning Reduce Motion off later never hides the screen.
        guard let animation else {
          shown = true
          return
        }
        withAnimation(animation) { shown = true }
      }
  }

  static let slide: CGFloat = 16
}

// MARK: - Model

/// Mirrors the coordinator's published state for SwiftUI while the window is shown. It is the
/// only subscriber of `OnboardingCoordinator.onChange` and holds no flow state of its own:
/// detaching it leaves the flow, its transfers and its visit untouched.
@MainActor
@Observable
final class SetupScreenModel {
  private(set) var state: OnboardingFlowState
  private(set) var isPracticeUsable: Bool
  let accessibilityPanel = SetupAccessibilityPanel()
  /// Changes on EVERY published step change, so a screen left and re-entered between two
  /// renders (a reset from Language straight back to Language) is a new screen with a fresh
  /// draft, never the old view kept alive by an unchanged step.
  private(set) var routeEpoch = 0
  /// Which on-screen view is showing: changes with the step, except between a pick and its own
  /// detail (Speech pick and Compare, AI polish pick and See all), which are one screen in the
  /// mockup, so the lips keep running and only the panel changes. `routeEpoch` still changes on
  /// every step, so mount reports and stale-action guards stay per step.
  private(set) var screenIdentity = 0

  /// Steps the mockup draws as one screen.
  static func sameScreen(_ a: OnboardingStep, _ b: OnboardingStep) -> Bool {
    let pairs: [Set<OnboardingStep>] = [
      [.speechPick, .speechCompare], [.polishPick, .polishSeeAll],
    ]
    return pairs.contains { $0.contains(a) && $0.contains(b) }
  }
  private weak var coordinator: OnboardingCoordinator?
  /// Reports a REAL screen on screen (telemetry M67); the presenter binds it to the session's
  /// observer. Placeholders never call it.
  @ObservationIgnored var onPresented: ((OnboardingStep, _ resumed: Bool) -> Void)?
  /// How the film ended (E integration); the presenter binds it to the session's observer.
  @ObservationIgnored var onFilmEnded: ((OnboardingTelemetry.FilmResult, FilmScene) -> Void)?
  /// True only while the window is on screen: a mounted view in a hidden window is not a view.
  private(set) var isWindowVisible = false
  /// Downloads is the CURRENT mounted route AND the window is on screen (plan M83): the runtime's
  /// countdown runs only then. The presenter binds it to `OnboardingRuntime.setDownloadsScreenVisible`.
  @ObservationIgnored var onDownloadsVisible: ((Bool) -> Void)?
  @ObservationIgnored private var downloadsVisible = false

  private func updateDownloadsVisibility() {
    let visible = isWindowVisible && mountedEpoch == routeEpoch && state.step == .downloads
    guard visible != downloadsVisible else { return }
    downloadsVisible = visible
    onDownloadsVisible?(visible)
  }
  /// The steps that have a real screen so far (D1 to D3a).
  static let realScreens: Set<OnboardingStep> = [
    .welcome, .language, .speechPick, .speechCompare, .polishIntro, .polishPick, .polishSeeAll,
    .downloads, .permissions, .key, .gettingReady, .practice, .film,
  ]

  /// Speech pick/Compare's pending engine (D2, M76): a UI selection only, alive while the flow
  /// stays on those two screens with the same language; never a choice until "Use <model>".
  private(set) var speechDraft: SpeechModelID?
  /// Owner facts the screens show, injected by the presenter (names, sizes, rechecks).
  @ObservationIgnored var sources = SetupScreenSources() {
    // A model made over a restored See all opens its committed cloud pick on Cloud once the
    // presenter installs the panel factory (M82 r1).
    didSet { if cloudPanel == nil { openSeeAll() } }
  }

  func setSpeechDraft(_ model: SpeechModelID) {
    guard state.step == .speechPick || state.step == .speechCompare else { return }
    speechDraft = model
  }

  /// AI polish pick/See all's pending model (D3a, M77): a UI selection only, alive while the flow
  /// stays on those two screens with the same language and Apple Intelligence state; never a
  /// choice until "Continue with <model>". Only a model that can be chosen now is accepted.
  private(set) var polishDraft: String?

  func setPolishDraft(_ id: String) {
    guard state.step == .polishPick || state.step == .polishSeeAll,
      SetupPolish.isSelectable(
        id, appleIntelligence: state.recommended.appleIntelligence,
        language: state.choices.languageMode)
    else { return }
    polishDraft = id
  }

  /// See all's two tabs (D3b, M82; mockup `allTabs`). A UI view only, never a choice.
  enum SeeAllTab: Equatable { case mac, cloud }

  /// The tab See all shows: Cloud when the committed pick is cloud polish, else On your Mac.
  private(set) var seeAllTab: SeeAllTab = .mac
  /// One cloud panel per See all visit, kept across tab switches (its typed key, the check for
  /// that key's revision and an explicit pick survive) and dropped when See all is left.
  @ObservationIgnored private(set) var cloudPanel: SetupCloudPanelModel?

  /// Shows a See all tab. Cloud needs the presenter's panel factory; without it the tab stays
  /// hidden and this does nothing.
  func showSeeAllTab(_ tab: SeeAllTab) {
    guard state.step == .polishSeeAll else { return }
    if tab == .cloud {
      guard let make = sources.makeCloudPanel else { return }
      if cloudPanel == nil {
        cloudPanel = make(state.choices.cloudProvider ?? .openAI)
      }
    }
    seeAllTab = tab
  }

  init(coordinator: OnboardingCoordinator) {
    self.coordinator = coordinator
    state = coordinator.state
    isPracticeUsable = coordinator.isPracticeUsable
    coordinator.onChange = { [weak self] in self?.refresh() }
  }

  /// The same events Setup's buttons send; the coordinator alone decides what happens.
  func send(_ event: OnboardingEvent) {
    coordinator?.send(event)
  }

  /// Whether `send(event)` would be accepted now (`OnboardingCoordinator.admits`).
  func admits(_ event: OnboardingEvent) -> Bool {
    coordinator?.admits(event) ?? false
  }

  /// The route epoch of the real screen that last mounted (its `onAppear`).
  @ObservationIgnored private var mountedEpoch: Int?

  /// The window is now on screen (or off). Coming on screen reports the screen already mounted.
  func setWindowVisible(_ visible: Bool) {
    isWindowVisible = visible
    if visible { reportIfShown() }
    updateDownloadsVisibility()
  }

  /// A real screen mounted for route `epoch` (its `onAppear`). The one presentation producer:
  /// a row is reported only for the CURRENT route's mounted real screen while the window is
  /// visible, so a step skipped between two renders never reports (M75 review r1).
  func screenMounted(_ step: OnboardingStep, epoch: Int) {
    guard epoch == routeEpoch, step == state.step else { return }
    mountedEpoch = epoch
    reportIfShown()
    updateDownloadsVisibility()
  }

  private func reportIfShown() {
    guard isWindowVisible, mountedEpoch == routeEpoch, Self.realScreens.contains(state.step),
      let coordinator
    else { return }
    onPresented?(state.step, coordinator.resumedFromCheckpoint)
  }

  /// Re-reads the coordinator (its `onChange` fires after every published change).
  func refresh() {
    guard let coordinator else { return }
    let previous = state
    state = coordinator.state
    isPracticeUsable = coordinator.isPracticeUsable
    if state.step != .permissions || state.readiness.accessibilityGranted
      || state.readiness.accessibilityLimited
    {
      accessibilityPanel.dismiss()
    }
    if state.step != previous.step {
      if previous.step == .practice { sources.practiceProgress?.reset() }
      routeEpoch &+= 1
      if !Self.sameScreen(previous.step, state.step) { screenIdentity &+= 1 }
    }
    updateDownloadsVisibility()
    let languageChanged = state.choices.languageMode != previous.choices.languageMode
    let onSpeechPair = state.step == .speechPick || state.step == .speechCompare
    if !onSpeechPair || languageChanged { speechDraft = nil }
    let onPolishPair = state.step == .polishPick || state.step == .polishSeeAll
    if !onPolishPair || languageChanged
      || state.recommended.appleIntelligence != previous.recommended.appleIntelligence
    {
      polishDraft = nil
    }
    if state.step != .polishSeeAll {
      seeAllTab = .mac
      dropCloudPanel()
    } else if previous.step != .polishSeeAll {
      openSeeAll()
    }
  }

  /// Entering See all: Cloud when the committed pick is cloud polish, else On your Mac.
  private func openSeeAll() {
    guard state.step == .polishSeeAll else { return }
    showSeeAllTab(state.choices.polish == OnboardingChoices.polishCloud ? .cloud : .mac)
  }

  /// The panel's unpassed key writes go with it (M82 r1).
  private func dropCloudPanel() {
    cloudPanel?.dispose()
    cloudPanel = nil
  }

  /// Stops mirroring. Only this model's subscription is removed.
  func detach() {
    accessibilityPanel.dismiss()
    isWindowVisible = false
    updateDownloadsVisibility()
    onDownloadsVisible = nil
    onPresented = nil
    dropCloudPanel()
    coordinator?.onChange = nil
    coordinator = nil
  }
}

/// Owner facts the Setup screens show, gathered by the presenter from the session's owners
/// (plan M76, M77). Values and closures only: nothing here stores or decides.
struct SetupScreenSources {
  /// The Parakeet model the Mac presents (`ModelDeliveryHome.parakeetModelLabel`), so the speech
  /// card's name and download size describe the same model. nil: the shipped model's.
  var parakeetModelName: (@MainActor () -> String)?
  /// EG-1's manifest sizes, measured facts and versions (`PolishSetupWiring.egOneSizeCatalog`).
  var egOneSizeCatalog = EGOneSizeCatalog()
  /// S1-mini's manifest total (`OnboardingLiveMapping.s1MiniBundledBytes`).
  var s1MiniDownloadBytes: Int64? = OnboardingLiveMapping.s1MiniBundledBytes
  /// This Mac's installed memory, for the EG-1 tiles' "Tight on this Mac".
  var physicalMemoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory
  /// The runtime's approved Apple Intelligence recheck ("Check again"); nil hides the link.
  var recheckAppleIntelligence: (@MainActor () -> Void)?
  /// The shortcut screen's owners (D5); nil renders the shipped shortcut with no live listener.
  var shortcut: SetupShortcutSources?
  /// The permissions screen's owners (D4b); nil renders "not asked" with inert actions.
  var permissions: SetupPermissionsSources?
  /// Downloads and Getting ready's picture of the current picks (D4a, M83), read live in the
  /// view body so owner changes redraw it.
  var downloads: (@MainActor () -> OnboardingDownloadsPresentation)?
  /// Downloads and Getting ready actions, all through the coordinator (D4a, M83).
  var downloadActions = SetupDownloadActions()
  /// #4845: Getting ready's Skip ahead offer and its two buttons, through the runtime. nil hides
  /// the offer (render fixtures).
  var skipAhead: SetupSkipAheadSources?
  /// #4845 D-H: a practice take reached the expected editor (verified receipt). The coordinator
  /// keeps the first one per window visit for the Skip ahead summary.
  var practiceDelivered: (@MainActor () -> Void)?
  /// Hides the Setup window; the flow, its transfers and its visit continue (the presenter's
  /// close path). nil hides Getting ready's close link.
  var closeSetup: (@MainActor () -> Void)?
  /// Builds See all's cloud panel over the saved-key, credential and discovery owners Settings
  /// uses (`SetupCloudPanelModel.live`, D3b). nil hides the Cloud tab.
  var makeCloudPanel: (@MainActor (LLMProvider) -> SetupCloudPanelModel)?
  /// The closing film's place for this Setup session (E review r1); nil: the film keeps it in
  /// its own view only.
  var filmPlayback: SetupFilmPlayback?
  var practice: SetupPracticeSources?
  var practiceProgress: SetupPracticeProgress?
  var reportStarted: (@MainActor () -> Void)?
  /// #5414: whether choosing this speech model instead would pass the live disk check
  /// (`OnboardingCoordinator.fitsOnDisk`). nil (render fixtures): every model fits.
  var speechFitsOnDisk: (@MainActor (SpeechModelID) -> Bool)?
  /// #5414: whether Setup's advice suggests Cohere Small over Large on this Mac
  /// (`CohereSizeAdvice`), for Large's "Slower on this Mac". Follows the DEBUG profile like the
  /// recommendation does.
  var adviceSuggestsSmall: @MainActor () -> Bool = { SetupAdvice.suggestsCohereSmall }
}

/// The two permissions' owners for Setup's Permissions screen (#4528 D4b, plan M81).
struct SetupPermissionsSources {
  /// Cached resolved microphone state (`nil` until the initial off-main read completes).
  var microphone: @MainActor () -> AVAuthorizationStatus?
  /// Cached resolved Accessibility trust (`nil` until the initial off-main read completes).
  var accessibilityAllowed: @MainActor () -> Bool?
  /// #4923: the permission owner's Accessibility classification. When supplied the Permissions
  /// screen reads it instead of raw trust: pending shows Checking, limited shows the repair box.
  var accessibilityAccess: (@MainActor () -> PermissionsService.AccessibilityAccess?)? = nil
  /// #4923: the limited repair restart was refused (the box adds the quit-and-reopen line).
  var limitedRelaunchRefused: @MainActor () -> Bool = { false }
  /// #5647: the limited restart is admitted and still wanted (the box says the app restarts).
  var limitedRestartPending: @MainActor () -> Bool = { false }
  /// #5625: a Choose Apps repair is under way, so the box stays while access reads off.
  var repairUnderway: @MainActor () -> Bool = { false }
  /// The dictation key's spoken name for the Accessibility card ("Right Option").
  var dictationKey: @MainActor () -> String
  var actions: SetupPermissionsActions
}

/// The coordinator's own actions for Downloads and Getting ready (plan M83). Views never call a
/// delivery or engine owner directly.
struct SetupDownloadActions {
  /// Both current downloads again (clears a block; rechecks disk).
  var retryDownloads: @MainActor () -> Void = {}
  /// Both current downloads stopped (the owners' explicit cancels).
  var cancelDownloads: @MainActor () -> Void = {}
  var retryWarmup: @MainActor () -> Void = {}
  var retryPolish: @MainActor () -> Void = {}
}

/// What Getting ready shows of the Skip ahead offer (#4845 D-B): the runtime's form, its window
/// visit and the pick it was earned for, and the time-left estimate. Plain values.
struct SetupSkipAheadOffer: Equatable {
  var form: OnboardingSkipOffer.Form
  var visit: Int
  var pick: String?
  var secondsLeft: Double?

  static let hidden = SetupSkipAheadOffer(form: .hidden, visit: 0, pick: nil, secondsLeft: nil)
}

/// The runtime's Skip ahead reads and presses (#4845 D-B). Every press names the visit and pick
/// the screen showed; the runtime and coordinator re-check both before anything changes.
struct SetupSkipAheadSources {
  var offer: @MainActor () -> SetupSkipAheadOffer
  var skip: @MainActor (_ visit: Int, _ pick: String) -> Void
  var keepWaiting: @MainActor (_ visit: Int, _ pick: String) -> Void
}

/// The record shortcut's owners for Setup's key screen (#4528 D5, plan M80).
struct SetupShortcutSources {
  /// The saved record shortcut, read live (`SettingsManager.shortcutBindings.record`).
  var binding: @MainActor () -> ShortcutBinding
  /// The checked save (`ShortcutSettings.assign(_:to: .record, in:)`); a refusal writes nothing.
  var change: @MainActor (ShortcutBinding) -> ShortcutRefusal?
  var monitor: any SetupShortcutMonitoring
  /// `DictationRuntime.suspendHotkeys()/resumeHotkeys()`; the screen balances them.
  var suspendHotkeys: @MainActor () -> Void
  var resumeHotkeys: @MainActor () -> Void
}

// MARK: - Router

/// Every presentable step has exactly one branch; `done` closes Setup and is never shown. The
/// model reports a real screen's presentation (telemetry M67) while the window is visible;
/// placeholders report nothing.
struct SetupScreenRouter: View {
  let model: SetupScreenModel
  /// #5444: the window is shorter than the design. Every screen without a page scroll of its own
  /// then scrolls as one page (`SetupShortPage`); Downloads, Getting ready and Practice already do.
  var short = false

  var body: some View {
    switch model.state.step {
    case .welcome: page { SetupWelcomeScreen(model: model, epoch: model.routeEpoch) }
    case .language: page { SetupLanguageScreen(model: model, epoch: model.routeEpoch) }
    // One branch per mockup screen, so moving between a pick and its detail keeps the view.
    case .speechPick, .speechCompare:
      page {
        SetupSpeechScreen(
          model: model, epoch: model.routeEpoch, comparing: model.state.step == .speechCompare)
      }
    case .polishIntro: page { SetupPolishIntroScreen(model: model, epoch: model.routeEpoch) }
    case .polishPick, .polishSeeAll:
      page {
        SetupPolishScreen(
          model: model, epoch: model.routeEpoch, seeAll: model.state.step == .polishSeeAll)
      }
    case .downloads: SetupGateScreen(model: model, epoch: model.routeEpoch, screen: .downloads)
    case .permissions: page { SetupPermissionsRoute(model: model, epoch: model.routeEpoch) }
    case .key: page { SetupKeyRoute(model: model, epoch: model.routeEpoch) }
    case .gettingReady:
      SetupGateScreen(model: model, epoch: model.routeEpoch, screen: .gettingReady)
    case .practice:
      if let sources = model.sources.practice, let progress = model.sources.practiceProgress {
        SetupPracticeRoute(
          model: model, epoch: model.routeEpoch, sources: sources, progress: progress)
      } else {
        page { SetupPracticeUnavailable(model: model) }
      }
    case .film: page { SetupFilmRoute(model: model, epoch: model.routeEpoch) }
    case .done: EmptyView()
    }
  }

  private func page<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    SetupShortPage(short: short, epoch: model.routeEpoch, content: content())
  }
}

/// A screen that does not scroll by itself, on a short window (#5444): it keeps its design height
/// (`SetupLayout.screenAreaHeight`) inside one vertical scroll, and a new step (also Speech pick
/// to Compare, which keeps the same view) starts at the top. On a normal window it is the screen
/// itself, unchanged.
private struct SetupShortPage<Content: View>: View {
  let short: Bool
  let epoch: Int
  let content: Content

  private static var top: String { "setup-page-top" }

  var body: some View {
    if short {
      ScrollViewReader { proxy in
        ScrollView {
          content.frame(height: SetupLayout.screenAreaHeight).id(Self.top)
        }
        .scrollBounceBehavior(.basedOnSize)
        .onChange(of: epoch) { proxy.scrollTo(Self.top, anchor: .top) }
      }
    } else {
      content
    }
  }
}

/// The permissions step: the D4b screen over the injected owners. The states are read on every
/// render; the coordinator's readiness changes (the runtime observes both permissions) re-render it,
/// and the flow's own auto-advance moves on once both are on. Sends only `next` and `back`.
private struct SetupPermissionsRoute: View {
  let model: SetupScreenModel
  let epoch: Int

  var body: some View {
    let sources = model.sources.permissions
    // Reading the flow's grants subscribes this route to them, so a change re-renders it with
    // fresh live states (the screen keeps its own waiting rows and bounce).
    let _ = (
      model.state.readiness.microphoneGranted, model.state.readiness.accessibilityGranted,
      model.state.readiness.accessibilityLimited, model.state.readiness.accessibilityChecking
    )
    let micStatus = sources?.microphone()
    let ax = SetupPermissions.accessibilityInputs(
      sources?.accessibilityAccess.map { .classified($0()) }
        ?? .raw(sources?.accessibilityAllowed()))
    let showsRepair = ax.limited || (sources?.repairUnderway() ?? false)
    SetupPermissionsScreen(
      microphone: .init(micStatus),
      accessibilityAllowed: ax.allowed,
      accessibilityResolved: ax.resolved || showsRepair,
      accessibilityLimited: showsRepair,
      limitedRelaunchRefused: showsRepair && (sources?.limitedRelaunchRefused() ?? false),
      limitedRestartPending: showsRepair && (sources?.limitedRestartPending() ?? false),
      dictationKey: sources?.dictationKey() ?? "", accessibilityPanel: model.accessibilityPanel,
      actions: sources?.actions ?? SetupPermissionsActions(microphone: {}, accessibility: { _ in }),
      onContinue: { if model.state.step == .permissions { model.send(.next) } },
      onBack: { if model.state.step == .permissions { model.send(.back) } }
    )
    .onAppear { model.screenMounted(.permissions, epoch: epoch) }
  }
}

/// The key step: the D5 shortcut screen over the injected owners; it reports its presentation and
/// sends only `next` and `back`.
private struct SetupKeyRoute: View {
  let model: SetupScreenModel
  let epoch: Int

  var body: some View {
    let sources = model.sources.shortcut
    SetupShortcutScreen(
      binding: sources?.binding() ?? ShortcutBindings.shipped.record,
      changeShortcut: { sources?.change($0) },
      onContinue: { if model.state.step == .key { model.send(.next) } },
      onBack: { if model.state.step == .key { model.send(.back) } },
      monitor: sources?.monitor,
      suspendHotkeys: { sources?.suspendHotkeys() },
      resumeHotkeys: { sources?.resumeHotkeys() }
    )
    .onAppear { model.screenMounted(.key, epoch: epoch) }
  }
}

/// Practice without its recording inputs. The live session always supplies them
/// (`SetupSession.live`), so only fixtures reach this; if anything else ever did, the person
/// still has a way forward (D6): Practice's own Skip practice.
private struct SetupPracticeUnavailable: View {
  let model: SetupScreenModel

  var body: some View {
    VStack(spacing: 0) {
      Spacer(minLength: 0)
      SetupFooter(title: "Skip practice", action: { model.send(.skipPractice) }) { EmptyView() }
    }
  }
}

// MARK: - Step strip

/// The six-step progress strip (mockup `stepSegs`): done steps at 72% accent, the current step
/// full accent, later steps the hairline color. Hidden on Welcome, Film and done.
struct SetupStepStrip: View {
  let step: OnboardingStep

  /// Mockup `STEP_OF` / `STEP_NAMES`.
  static func index(of step: OnboardingStep) -> Int? {
    switch step {
    case .language: 0
    case .speechPick, .speechCompare: 1
    case .polishIntro, .polishPick, .polishSeeAll, .downloads: 2
    case .permissions: 3
    case .key: 4
    case .gettingReady, .practice: 5
    case .welcome, .film, .done: nil
    }
  }

  static let count = 6

  var body: some View {
    HStack(spacing: 0) {
      if let current = Self.index(of: step) {
        HStack(spacing: SetupLayout.segmentGap) {
          ForEach(0..<Self.count, id: \.self) { index in
            Capsule()
              .fill(Self.fill(index: index, current: current))
              .frame(width: SetupLayout.segmentWidth, height: SetupLayout.segmentHeight)
          }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.label(current: current))
      }
      Spacer(minLength: 0)
    }
  }

  private static func fill(index: Int, current: Int) -> Color {
    if index < current { return Color.obAccent.opacity(0.72) }
    if index == current { return Color.obAccent }
    return Color.firstRunRule
  }

  private static func label(current: Int) -> Text {
    let name: LocalizedStringResource =
      switch current {
      case 0: "Language"
      case 1: "Speech model"
      case 2: "AI polish"
      case 3: "Permissions"
      case 4: "Your key"
      default: "First dictation"
      }
    return Text("Step \(current + 1) of \(count): \(String(localized: name))")
  }
}
