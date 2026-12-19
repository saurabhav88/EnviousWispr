import AppKit
import EnviousWisprCore
import EnviousWisprServices
import SwiftUI
import Testing

@testable import EnviousWisprAppKit
import EnviousWisprAppKitTestSupport

@MainActor
@Suite("What's New menu", .tags(.productOutcome))
struct WhatsNewMenuTests {
  @Test("Current release retains every entry in source order, with its original full descriptions")
  func currentRelease() {
    let entries = WhatsNewMenuPresentation.entries(version: "2.5.2")
    #expect(
      entries.map(\.id) == [
        "privacy-controls", "word-check-memory", "help-before-feedback",
        "keybind-conflict-warning", "clipboard-restored-in-chrome",
        "paste-to-starting-chrome-window", "longer-undo-for-learned-words",
        "self-learning-skips-punctuation",
      ])
    let original = WhatsNewContent.entries.filter { $0.version == "2.5.2" }
    #expect(entries.map(\.description) == original.map(\.description))
    #expect(WhatsNewMenuPresentation.entries(version: "no-such-release").isEmpty)
  }

  @Test("The settings announcement leads the menu")
  func settingsAnnouncementLeads() throws {
    let entry = try #require(WhatsNewMenuPresentation.entries(version: "2.5.3").first)
    #expect(entry.id == "settings-easier-to-find")
    // Founder 2026-10-07: the 2.5.3 note names the redesign and search only; the old -> new
    // path table moved to the help article (#3456), so the menu entry carries no list.
    #expect(entry.bullets.isEmpty)
  }

  @Test("Existing full descriptions use their localized entry keys and English fallback")
  func localizedCopyAndFallback() throws {
    let root = TestTemporaryDirectory.url.appending(path: "ew-gift-\(UUID()).bundle")
    defer { try? FileManager.default.removeItem(at: root) }
    let resources = root.appending(path: "en.lproj")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    let table = [
      "whatsNew.privacy-controls.title": "Translated title",
      "whatsNew.privacy-controls.description": "Translated existing description",
      "whatsNew.future-entry.description": "Translated full description",
      "whatsNew.future-entry.bullet.0": "Translated first point",
    ]
    let data = try PropertyListSerialization.data(
      fromPropertyList: table, format: .binary, options: 0)
    try data.write(to: resources.appending(path: "Localizable.strings"))
    let bundle = try #require(Bundle(url: root))
    let known = try #require(WhatsNewContent.entries.first { $0.id == "privacy-controls" })
    let future = WhatsNewContent.Entry(
      id: "future-entry", icon: "gift", title: "Future", description: "Full English description",
      bullets: ["First point", "Second point"], version: "2.5.2")
    let rows = WhatsNewMenuPresentation.entries(
      from: [known, future], version: "2.5.2", bundle: bundle)
    #expect(rows.map(\.title) == ["Translated title", "Future"])
    #expect(
      rows.map(\.description) == ["Translated existing description", "Translated full description"])
    #expect(
      WhatsNewMenuPresentation.entries(from: [future], version: "2.5.2").first?.description
        == "Full English description")
    // Bullets reach the menu, each localized by its own key with English fallback.
    #expect(rows.map(\.bullets) == [[], ["Translated first point", "Second point"]])
  }

  @Test("Toolbar rendering and an unfulfilled open request leave unread notes intact")
  func renderingDoesNotMarkSeen() throws {
    _ = NSApplication.shared
    let defaults = try #require(TestDefaults.suite("ew.gift.\(UUID().uuidString)"))
    defaults.set("old-version", forKey: WhatsNewConstants.lastSeenVersionDefaultsKey)
    let settings = SettingsManager(defaults: defaults)
    let host = NSHostingView(
      rootView: WhatsNewToolbarButton()
        .environment(settings).environment(UpdateCoordinatorHolder()))
    _ = host.fittingSize
    var presentation = WhatsNewMenuPresentation()
    presentation.didOpen(settings: settings)
    presentation.requestOpen()
    #expect(settings.hasUnreadWhatsNew == true)
    #expect(defaults.string(forKey: WhatsNewConstants.lastSeenVersionDefaultsKey) == "old-version")
  }

  @Test("Actual open clears and persists unread; dismissal and reopening are harmless")
  func seenOnOpen() throws {
    let defaults = try #require(TestDefaults.suite("ew.gift.\(UUID().uuidString)"))
    defaults.set("old-version", forKey: WhatsNewConstants.lastSeenVersionDefaultsKey)
    let settings = SettingsManager(defaults: defaults)
    var presentation = WhatsNewMenuPresentation()
    presentation.requestOpen()
    presentation.didOpen(settings: settings)
    #expect(settings.hasUnreadWhatsNew == false)
    // #3729: follows the content version, so a release bump never edits this test.
    #expect(
      defaults.string(forKey: WhatsNewConstants.lastSeenVersionDefaultsKey)
        == WhatsNewConstants.currentContentVersion)
    presentation.dismiss()
    #expect(presentation.isPresented == false)
    presentation.requestOpen()
    presentation.didOpen(settings: settings)
    #expect(settings.lastSeenWhatsNewVersion == WhatsNewConstants.currentContentVersion)
  }

  @Test("Update copy states only what the availability service knows")
  func honestUpdateStatus() {
    #expect(WhatsNewMenuPresentation.updateStatus(nil) == .unavailable)
    #expect(
      WhatsNewMenuPresentation.updateStatus(UpdateAvailabilityService.UpdateState.none)
        == .checkPrompt)
    #expect(WhatsNewMenuPresentation.updateStatus(.resolving) == .opening)
    let update = UpdateAvailabilityService.AvailableUpdate(
      versionString: "2503", displayVersion: "2.5.3", isCriticalUpdate: false)
    #expect(WhatsNewMenuPresentation.updateStatus(.available(update)) == .available("2.5.3"))
    // The idle prompt repeated the bottom button and is gone; the reason the button is
    // disabled still shows.
    #expect(
      WhatsNewMenuPresentation.updateStatus(nil).headline
        == String(localized: "Update status unavailable"))
    #expect(
      WhatsNewMenuPresentation.updateStatus(UpdateAvailabilityService.UpdateState.none).headline
        == nil)
    #expect(
      WhatsNewMenuPresentation.updateStatus(.resolving).headline
        == String(localized: "Opening update…"))
    #expect(
      WhatsNewMenuPresentation.updateStatus(.available(update)).headline
        == String(localized: "Version \("2.5.3") is available"))
    #expect(WhatsNewMenuPresentation.UpdateStatus.unavailable.canCheck == false)
    #expect(WhatsNewMenuPresentation.UpdateStatus.opening.canCheck == false)
    #expect(WhatsNewMenuPresentation.UpdateStatus.checkPrompt.canCheck == true)
    #expect(WhatsNewMenuPresentation.UpdateStatus.available("2.5.3").canCheck == true)
  }

  @Test("Reduce Motion gift draws the old timeline's pixels at phase 0.25 (#5175)")
  func reduceMotionGiftMatchesBase() throws {
    let colors = [  // literal pre-#5175 rainbow, not the code under test
      (1.0, 0.165, 0.251), (1.0, 0.549, 0.0), (1.0, 0.843, 0.0), (0.0, 0.98, 0.604),
      (0.118, 0.565, 1.0), (0.541, 0.169, 0.886),
    ].map { Color(red: $0.0, green: $0.1, blue: $0.2) }
    func base(_ p: Double) -> some View {
      TimelineView(.animation(minimumInterval: 1.0, paused: false)) { _ in
        LinearGradient(
          colors: colors, startPoint: UnitPoint(x: p - 1, y: 0), endPoint: UnitPoint(x: p, y: 1)
        ).mask(Image(systemName: "gift").font(.system(size: 15, weight: .semibold)))
          .compositingGroup()
      }
    }
    func bytes(_ view: some View) -> Data? {
      let renderer = ImageRenderer(content: view.frame(width: 18, height: 18))
      renderer.scale = 2
      return renderer.cgImage?.dataProvider?.data as Data?
    }
    let old = try #require(bytes(base(0.25)))
    #expect(try #require(bytes(base(0.75))) != old)  // control: another phase differs
    #expect(bytes(WhatsNewGiftGlyph.unreadRainbowGlyph(phase: 0.25)) == old)
  }

  @Test("Gift and Send Feedback share one square face, equal hit area and open look")
  func utilityButtonsShareOneFace() throws {
    _ = NSApplication.shared
    #expect(ToolbarUtilityFace.size == 30)
    #expect(ToolbarUtilityFace.borderOpacity(isOpen: true) > ToolbarUtilityFace.borderOpacity(isOpen: false))
    #expect(ToolbarUtilityFace.openTintOpacity(isOpen: false) == 0)
    #expect(ToolbarUtilityFace.openTintOpacity(isOpen: true) > 0)
    let defaults = try #require(TestDefaults.suite("ew.gift.\(UUID().uuidString)"))
    let settings = SettingsManager(defaults: defaults)
    let gift = NSHostingView(
      rootView: WhatsNewToolbarButton()
        .environment(settings).environment(UpdateCoordinatorHolder()))
    let feedback = NSHostingView(rootView: FeedbackToolbarButton().environment(settings))
    #expect(gift.fittingSize == feedback.fittingSize)
    #expect(gift.fittingSize == CGSize(width: ToolbarUtilityFace.size, height: ToolbarUtilityFace.size))
  }

  @Test("Both utility buttons wire their own popover state into the shared face")
  func utilityButtonsWireOpenState() throws {
    let gift = try String(
      contentsOf: RepoRoot.sourceURL("Sources/EnviousWisprAppKit/Views/Settings/WhatsNewMenuView.swift"),
      encoding: .utf8)
    let feedback = try String(
      contentsOf: RepoRoot.sourceURL("Sources/EnviousWisprAppKit/Views/Settings/FeedbackPopover.swift"),
      encoding: .utf8)
    #expect(gift.contains(".toolbarUtilityFace(isOpen: presentation.isPresented)"))
    #expect(feedback.contains(".toolbarUtilityFace(isOpen: isPresented)"))
    // The old per-button faces must not come back.
    #expect(!gift.contains("Capsule()"))
    #expect(!feedback.contains("Color.stAccentLight)"))
  }

  @Test("Dictate and Stop keep a readable white label on their lightest gradient stop")
  func recordButtonLabelContrast() {
    func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    func contrastWithWhite(_ s: RecordButtonFace.Stop) -> Double {
      let l = 0.2126 * lin(s.red) + 0.7152 * lin(s.green) + 0.0722 * lin(s.blue)
      return 1.05 / (l + 0.05)
    }
    for recording in [false, true] {
      for stop in RecordButtonFace.stops(recording: recording) {
        #expect(contrastWithWhite(stop) >= 4.5)
      }
    }
    // Control: the pre-change idle top stop did not clear 4.5.
    #expect(contrastWithWhite((0.604, 0.361, 0.965)) < 4.5)
  }
}
