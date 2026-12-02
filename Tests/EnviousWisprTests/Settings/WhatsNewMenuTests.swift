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

  // MARK: - Gift glyph pixel parity (#5175)

  /// The gift as it was before #5175 under Reduce Motion: a `TimelineView` whose phase is the
  /// constant 0.25, drawing the original gradient, mask and compositing group. Colors are
  /// copied literally so this oracle does not share the code under test.
  private struct BaseRainbowGift: View {
    let phase: Double?

    var body: some View {
      TimelineView(.animation(minimumInterval: 1.0, paused: false)) { context in
        let t = context.date.timeIntervalSinceReferenceDate
        let p = phase ?? (t.truncatingRemainder(dividingBy: 3.0) / 3.0)
        LinearGradient(
          colors: [
            Color(red: 1.0, green: 0.165, blue: 0.251),
            Color(red: 1.0, green: 0.549, blue: 0.0),
            Color(red: 1.0, green: 0.843, blue: 0.0),
            Color(red: 0.0, green: 0.98, blue: 0.604),
            Color(red: 0.118, green: 0.565, blue: 1.0),
            Color(red: 0.541, green: 0.169, blue: 0.886),
          ],
          startPoint: UnitPoint(x: p - 1.0, y: 0.0),
          endPoint: UnitPoint(x: p, y: 1.0)
        )
        .mask(Image(systemName: "gift").font(.system(size: 15, weight: .semibold)))
        .compositingGroup()
      }
      .frame(width: 18, height: 18)
      .accessibilityHidden(true)
    }
  }

  /// Renders at an exact backing scale and appearance; returns RGBA bytes.
  private func pixels<V: View>(of view: V, scale: CGFloat, dark: Bool) throws -> [UInt8] {
    let renderer = ImageRenderer(
      content: view.environment(\.colorScheme, dark ? .dark : .light))
    renderer.scale = scale
    let image = try #require(renderer.cgImage)
    #expect(image.width == Int(18 * scale))
    #expect(image.height == Int(18 * scale))
    var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
    let space = CGColorSpaceCreateDeviceRGB()
    let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
      guard
        let context = CGContext(
          data: buffer.baseAddress, width: image.width, height: image.height,
          bitsPerComponent: 8, bytesPerRow: image.width * 4, space: space,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
      else { return false }
      context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
      return true
    }
    #expect(drawn)
    return data
  }

  private func differingBytes(_ a: [UInt8], _ b: [UInt8]) -> Int {
    guard a.count == b.count else { return max(a.count, b.count) }
    return zip(a, b).filter { $0 != $1 }.count
  }

  @Test("Reduce Motion gift draws zero differing pixels versus the old timeline rendering")
  func reduceMotionGiftMatchesBase() throws {
    for scale in [CGFloat(1), CGFloat(2)] {
      for dark in [false, true] {
        let base = try pixels(of: BaseRainbowGift(phase: 0.25), scale: scale, dark: dark)
        let new = try pixels(
          of: WhatsNewGiftGlyph.unreadRainbowGlyph(phase: 0.25)
            .frame(width: 18, height: 18).accessibilityHidden(true),
          scale: scale, dark: dark)
        // Controls: the base render is not blank, and a different phase does differ.
        #expect(base.contains { $0 != 0 })
        let other = try pixels(of: BaseRainbowGift(phase: 0.75), scale: scale, dark: dark)
        #expect(differingBytes(base, other) > 0)
        #expect(
          differingBytes(base, new) == 0, "scale \(scale) dark \(dark)")
      }
    }
  }

  @Test("Motion-on gift draws identical pixels to the old timeline at a matched phase")
  func animatedGiftMatchesBaseAtMatchedPhase() throws {
    for phase in [0.0, 0.25, 0.5, 2.0 / 3.0, 0.999] {
      for scale in [CGFloat(1), CGFloat(2)] {
        for dark in [false, true] {
          let base = try pixels(of: BaseRainbowGift(phase: phase), scale: scale, dark: dark)
          let new = try pixels(
            of: TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { _ in
              WhatsNewGiftGlyph.unreadRainbowGlyph(phase: phase)
            }
            .frame(width: 18, height: 18).accessibilityHidden(true),
            scale: scale, dark: dark)
          #expect(
            differingBytes(base, new) == 0, "phase \(phase) scale \(scale) dark \(dark)")
        }
      }
    }
  }

  @Test("Gift glyph layout and accessibility are unchanged for unread and read")
  func giftLayoutAndAccessibility() {
    let unread = NSHostingView(rootView: WhatsNewGiftGlyph(isUnread: true))
    #expect(unread.fittingSize == CGSize(width: 18, height: 18))
    let read = NSHostingView(rootView: WhatsNewGiftGlyph(isUnread: false))
    #expect(read.fittingSize.width > 0)
    // Both glyphs are decorative; the button carries the label.
    #expect(unread.accessibilityChildren()?.isEmpty ?? true)
    #expect(read.accessibilityChildren()?.isEmpty ?? true)
  }
}
