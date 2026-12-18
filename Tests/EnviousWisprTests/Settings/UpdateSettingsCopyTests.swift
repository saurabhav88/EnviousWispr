import AppKit
import EnviousWisprCore
import EnviousWisprServices
import Observation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// Issue #5480: protects the App Settings > Appearance automatic-update row copy,
/// fallback OFF rendering when `UpdateCoordinatorHolder` is absent, and live toggle
/// synchronization with `UpdateCoordinator`.
///
/// When this fails, users see missing or wrong copy in App Settings > Appearance or
/// toggling "Install updates automatically" does not read or update Sparkle state.
@MainActor
@Suite("Update settings copy (#5480)", .tags(.productOutcome))
struct UpdateSettingsCopyTests {
  init() { _ = NSApplication.shared }

  @MainActor
  private final class FakePreferenceProbe: AutomaticUpdatesPreferenceProbe {
    enum WriteEvent: Equatable {
      case autoChecks(Bool)
      case autoDownloads(Bool)
    }

    var automaticallyChecksForUpdates: Bool {
      didSet { writeLog.append(.autoChecks(automaticallyChecksForUpdates)) }
    }
    var automaticallyDownloadsUpdates: Bool {
      didSet { writeLog.append(.autoDownloads(automaticallyDownloadsUpdates)) }
    }
    var allowsAutomaticUpdates: Bool
    var lastUpdateCheckDate: Date?
    var sessionInProgress: Bool
    private(set) var writeLog: [WriteEvent] = []

    init(
      autoChecks: Bool = false,
      autoDownloads: Bool = false,
      allowsAutomatic: Bool = true,
      lastCheck: Date? = nil,
      sessionInProgress: Bool = false
    ) {
      self.automaticallyChecksForUpdates = autoChecks
      self.automaticallyDownloadsUpdates = autoDownloads
      self.allowsAutomaticUpdates = allowsAutomatic
      self.lastUpdateCheckDate = lastCheck
      self.sessionInProgress = sessionInProgress
    }

    func checkForUpdatesInBackground() {}
  }

  @MainActor
  private final class FakeIdleProbe: SystemIdleProbing {
    func secondsSinceLastUserInput() -> TimeInterval? { 0 }
    func hasActiveDisplaySleepAssertion() -> Bool? { false }
  }

  @MainActor
  private final class FakeNotifier: UpdateNotifying {
    var onInstallTapped: (() -> Void)?
    func post(displayVersion: String) {}
    func activateTapRouting() {}
  }

  @MainActor
  private final class RenderState {
    var registrations: [SettingsMapRegistration] = []
    var focusKinds: [SettingsMapID: SettingsArrivalFocusKind] = [:]
    var anchors: [SettingsMapID: CGRect] = [:]
  }

  private func makeDefaults() throws -> (suiteName: String, defaults: UserDefaults) {
    let suiteName = "ew.updateSettingsCopy.\(UUID().uuidString)"
    let defaults = try #require(TestDefaults.suite(suiteName))
    defaults.removePersistentDomain(forName: suiteName)
    return (suiteName, defaults)
  }

  private func makeCoordinator(
    defaults: UserDefaults,
    probe: FakePreferenceProbe
  ) -> UpdateCoordinator {
    UpdateCoordinator(
      updaterController: nil,
      defaults: defaults,
      notifier: FakeNotifier(),
      attendedCheck: {},
      preferenceProbe: probe,
      systemIdleProbe: FakeIdleProbe(),
      workspaceNotificationCenter: NotificationCenter(),
      distributedNotificationCenter: NotificationCenter(),
      isDisplayAsleepProvider: { false },
      isScreenLockedProvider: { false }
    )
  }

  private func hostAppearanceView(
    settings: SettingsManager,
    defaults: UserDefaults,
    suiteName: String,
    holder: UpdateCoordinatorHolder?
  ) throws -> (
    host: NSHostingView<AnyView>,
    window: NSWindow,
    state: RenderState
  ) {
    let preference = AppLanguagePreference(defaults: defaults, domain: suiteName, shipped: ["en"])
    let state = RenderState()
    var view = AnyView(
      AppearanceSettingsView(languagePreference: preference)
        .environment(settings)
        .environment(\.settingsPR1Density, true)
    )
    if let holder {
      view = AnyView(view.environment(holder))
    }
    let observed = AnyView(
      view
        .frame(width: 750, height: 800)
        .onPreferenceChange(SettingsMapRegistrationKey.self) { value in
          MainActor.assumeIsolated { state.registrations = value }
        }
        .onPreferenceChange(SettingsArrivalFocusKey.self) { value in
          MainActor.assumeIsolated { state.focusKinds = value }
        }
        .overlayPreferenceValue(SettingsRevealAnchorKey.self) { places in
          GeometryReader { proxy in
            let rects = places.mapValues { proxy[$0.bounds] }
            Color.clear
              .onChange(of: rects, initial: true) { _, newRects in
                MainActor.assumeIsolated { state.anchors = newRects }
              }
          }
          .allowsHitTesting(false)
          .accessibilityHidden(true)
        }
    )

    let host = NSHostingView(rootView: observed)
    host.appearance = NSAppearance(named: .darkAqua)
    host.frame = NSRect(x: 0, y: 0, width: 750, height: 800)
    let window = NSWindow(
      contentRect: host.frame,
      styleMask: [.borderless],
      backing: .buffered,
      defer: false
    )
    window.appearance = host.appearance
    window.isReleasedWhenClosed = false
    window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
    window.contentView = host
    window.orderFrontRegardless()
    host.layoutSubtreeIfNeeded()
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    return (host, window, state)
  }

  private func bitmap(of host: NSView) throws -> NSBitmapImageRep {
    host.layoutSubtreeIfNeeded()
    host.window?.displayIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    return rep
  }

  private func changedPixels(
    _ lhs: NSBitmapImageRep,
    _ rhs: NSBitmapImageRep,
    in rect: CGRect
  ) -> Int {
    let scale = CGFloat(lhs.pixelsWide) / max(1, lhs.size.width)
    let clipped = rect.intersection(CGRect(origin: .zero, size: lhs.size))
    guard !clipped.isNull else { return 0 }
    var count = 0
    for y in stride(from: Int(clipped.minY * scale), to: Int(clipped.maxY * scale), by: 1) {
      for x in stride(from: Int(clipped.minX * scale), to: Int(clipped.maxX * scale), by: 1) {
        if lhs.colorAt(x: x, y: y) != rhs.colorAt(x: x, y: y) {
          count += 1
        }
      }
    }
    return count
  }

  private func clickToggle(in rowRect: CGRect, host: NSView, window: NSWindow) throws {
    let point = CGPoint(x: rowRect.maxX - 19, y: rowRect.midY)
    let location = NSPoint(x: point.x, y: host.bounds.height - point.y)
    for eventType in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
      let event = try #require(
        NSEvent.mouseEvent(
          with: eventType,
          location: location,
          modifierFlags: [],
          timestamp: ProcessInfo.processInfo.systemUptime,
          windowNumber: window.windowNumber,
          context: nil,
          eventNumber: 0,
          clickCount: 1,
          pressure: 1
        )
      )
      window.sendEvent(event)
    }
  }

  @Test("App Settings automatic-update copy resources and Settings Map node match approved English")
  func copyAndMapMetadata() throws {
    let title = String(localized: SettingsItemCopy.AppSettings.installUpdatesAutomatically)
    let short = String(localized: SettingsItemCopy.AppSettings.installUpdatesAutomaticallyShort)

    #expect(title == "Install updates automatically")
    #expect(short == "Download and apply updates quietly while the app is idle.")
    #expect(SettingsMapRef.id(.installUpdatesAutomatically).title == title)
    #expect(SettingsMapRef.id(.installUpdatesAutomatically).shortLine == short)

    let node = try #require(SettingsMap.byID[.installUpdatesAutomatically])
    #expect(node.structure == .item)
    #expect(node.item == .setting)
    #expect(node.parent == .sectionAppearance)
    #expect(node.destination == .appSettings(.appearance))
    #expect(node.visibility == .always)
    #expect(node.target == .installUpdatesAutomatically)
    #expect(node.fallbacks.isEmpty)

    let appearanceSource = try String(
      contentsOf: RepoRoot.sourceURL("Sources/EnviousWisprAppKit/Views/Settings/AppearanceSettingsView.swift"),
      encoding: .utf8
    )
    let expectedHelp =
      "When on, EnviousWispr downloads updates automatically and applies them quietly while your Mac is idle with no EnviousWispr window open."
    #expect(appearanceSource.contains(expectedHelp))
    for text in [title, short, expectedHelp] {
      #expect(text.contains("\u{2014}") == false)
      #expect(text.contains("\u{2013}") == false)
    }
  }

  @Test("AppearanceSettingsView renders default OFF as an enabled control when UpdateCoordinatorHolder is nil")
  func rendersDefaultOffWithoutUpdateCoordinatorHolder() async throws {
    let (nilSuite, nilDefaults) = try makeDefaults()
    defer { nilDefaults.removePersistentDomain(forName: nilSuite) }
    let nilSettings = SettingsManager(defaults: nilDefaults)
    let nilHosted = try hostAppearanceView(
      settings: nilSettings,
      defaults: nilDefaults,
      suiteName: nilSuite,
      holder: nil
    )
    defer {
      nilHosted.window.orderOut(nil)
      nilHosted.window.contentView = nil
    }
    await SettingsArrivalFocusTests.afterQueuedMainWork()
    let nilRowRect = try #require(nilHosted.state.anchors[.installUpdatesAutomatically])
    #expect(
      nilHosted.state.registrations.contains(.mapped(.installUpdatesAutomatically)),
      "row did not register in Settings Map"
    )
    #expect(
      nilHosted.state.focusKinds[.installUpdatesAutomatically] == .control,
      "toggle must stay enabled when UpdateCoordinatorHolder is nil"
    )
    let nilBitmap = try bitmap(of: nilHosted.host)

    // Compare pixels inside the row against live OFF and live ON initial renders
    // (fresh hosts avoid waiting on BrandedToggleTrack's 0.3s cosmetic spring).
    let (refOffSuite, refOffDefaults) = try makeDefaults()
    defer { refOffDefaults.removePersistentDomain(forName: refOffSuite) }
    let refOffSettings = SettingsManager(defaults: refOffDefaults)
    let offProbe = FakePreferenceProbe(autoChecks: false, autoDownloads: false)
    let offCoordinator = makeCoordinator(defaults: refOffDefaults, probe: offProbe)
    let offHolder = UpdateCoordinatorHolder()
    offHolder.coordinator = offCoordinator
    let refOffHosted = try hostAppearanceView(
      settings: refOffSettings,
      defaults: refOffDefaults,
      suiteName: refOffSuite,
      holder: offHolder
    )
    defer {
      refOffHosted.window.orderOut(nil)
      refOffHosted.window.contentView = nil
    }
    await SettingsArrivalFocusTests.afterQueuedMainWork()
    let refOffBitmap = try bitmap(of: refOffHosted.host)
    #expect(
      changedPixels(nilBitmap, refOffBitmap, in: nilRowRect) == 0,
      "missing UpdateCoordinatorHolder must render identically to OFF"
    )

    let (refOnSuite, refOnDefaults) = try makeDefaults()
    defer { refOnDefaults.removePersistentDomain(forName: refOnSuite) }
    let refOnSettings = SettingsManager(defaults: refOnDefaults)
    let onProbe = FakePreferenceProbe(autoChecks: true, autoDownloads: true)
    let onCoordinator = makeCoordinator(defaults: refOnDefaults, probe: onProbe)
    let onHolder = UpdateCoordinatorHolder()
    onHolder.coordinator = onCoordinator
    let refOnHosted = try hostAppearanceView(
      settings: refOnSettings,
      defaults: refOnDefaults,
      suiteName: refOnSuite,
      holder: onHolder
    )
    defer {
      refOnHosted.window.orderOut(nil)
      refOnHosted.window.contentView = nil
    }
    await SettingsArrivalFocusTests.afterQueuedMainWork()
    let refOnBitmap = try bitmap(of: refOnHosted.host)
    #expect(
      changedPixels(nilBitmap, refOnBitmap, in: nilRowRect) > 0,
      "positive control: ON render must visually differ from default OFF (rowRect=\(nilRowRect))"
    )

    // Clicking with nil holder must be a safe no-op.
    try clickToggle(in: nilRowRect, host: nilHosted.host, window: nilHosted.window)
    await SettingsArrivalFocusTests.afterQueuedMainWork()
    #expect(changedPixels(nilBitmap, try bitmap(of: nilHosted.host), in: nilRowRect) == 0)
  }

  @Test("Live AppearanceSettingsView toggle binding syncs ON and OFF with UpdateCoordinatorHolder")
  func liveBindingSyncsWithUpdateCoordinatorHolder() async throws {
    let (suiteName, defaults) = try makeDefaults()
    defer { defaults.removePersistentDomain(forName: suiteName) }
    let settings = SettingsManager(defaults: defaults)
    let probe = FakePreferenceProbe(autoChecks: false, autoDownloads: false)
    let coordinator = makeCoordinator(defaults: defaults, probe: probe)
    // Start with empty holder like app launch, then attach coordinator later.
    let holder = UpdateCoordinatorHolder()

    let hosted = try hostAppearanceView(
      settings: settings,
      defaults: defaults,
      suiteName: suiteName,
      holder: holder
    )
    defer {
      hosted.window.orderOut(nil)
      hosted.window.contentView = nil
    }
    await SettingsArrivalFocusTests.afterQueuedMainWork()
    let rowRect = try #require(hosted.state.anchors[.installUpdatesAutomatically])
    #expect(coordinator.automaticallyInstallsUpdates == false)

    holder.coordinator = coordinator
    await SettingsArrivalFocusTests.afterQueuedMainWork()

    // View -> Coordinator: click toggle ON.
    try clickToggle(in: rowRect, host: hosted.host, window: hosted.window)
    await SettingsArrivalFocusTests.afterQueuedMainWork()
    #expect(coordinator.automaticallyInstallsUpdates == true)
    #expect(probe.automaticallyChecksForUpdates == true)
    #expect(probe.automaticallyDownloadsUpdates == true)
    #expect(probe.writeLog == [.autoChecks(true), .autoDownloads(true)])

    // View -> Coordinator: click toggle OFF.
    try clickToggle(in: rowRect, host: hosted.host, window: hosted.window)
    await SettingsArrivalFocusTests.afterQueuedMainWork()
    #expect(coordinator.automaticallyInstallsUpdates == false)
    #expect(probe.automaticallyDownloadsUpdates == false)
    #expect(probe.writeLog == [.autoChecks(true), .autoDownloads(true), .autoDownloads(false)])

    // Coordinator -> View: external ON update is reflected by next user click toggling OFF.
    coordinator.setAutomaticallyInstallsUpdates(true)
    await SettingsArrivalFocusTests.afterQueuedMainWork()
    #expect(coordinator.automaticallyInstallsUpdates == true)
    try clickToggle(in: rowRect, host: hosted.host, window: hosted.window)
    await SettingsArrivalFocusTests.afterQueuedMainWork()
    #expect(coordinator.automaticallyInstallsUpdates == false)
    #expect(probe.automaticallyDownloadsUpdates == false)
  }
}
