import AppKit
import EnviousWisprCore
import Foundation
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

/// #2303: the recording pill obeys macOS Reduce Motion.
///
/// **Product Outcome.** When these fail, a person who has told macOS to calm every app down is
/// still shown a hairline breathing on a two-second loop, a red one flashing three times a
/// second, or lips pulsing, on the surfaces they see during every dictation.
///
/// **These rows read PIXELS, because the whole subject is paint.** `RenderedPillHarness` records
/// that `fittingSize` is blind to colour and opacity, so no size assertion can see this change at
/// all. `AppearanceRenderHarness` (now `DesignRenderHarness`, #4506) established the mechanism used here.
///
/// **WHAT THESE ROWS DO NOT BIND, stated rather than left to be discovered.** No row constructs
/// `RecordingOverlayView`, so its two container gates — the lock transition and the notice
/// cross-fade — have only the helper's own row behind them; if a call site stopped passing the
/// helper, nothing here would go red. And no row proves a hairline VISIBLY breathes, stops, or
/// resumes: an off-screen `NSHostingView` does not advance a `repeatForever` (measured
/// 2026-09-09, three renders 0.4 s apart of a breathing capsule are byte-identical), so the
/// re-arm rows read the target the view reports instead. Both are Live UAT rows.
///
/// **Nothing here freezes an absolute reading.** Every row is a RELATION between renders taken in
/// ONE process, which is what survives another Mac's font metrics and rendering defaults
/// (`validation-discipline.md` RULE: measure-with-the-real-tool-never-a-simulation). Each
/// difference row is paired with a control proving the instrument is deterministic, so a renderer
/// returning noise would fail rather than pass.
@MainActor
@Suite(.tags(.productOutcome, .localParallel))
struct OverlayReduceMotionTests {

  init() { _ = NSApplication.shared }

  /// Paint one view at a fixed box and return the encoded pixels.
  private static func pixels(
    _ view: some View,
    reduceMotion: Bool,
    size: CGSize = CGSize(width: 200, height: 44)
  ) throws -> Data {
    let sized = view.frame(width: size.width, height: size.height)
    let host = NSHostingView(
      rootView: AnyView(sized.environment(\.overlayReduceMotionOverride, reduceMotion)))
    host.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()

    let rep = try #require(
      host.bitmapImageRepForCachingDisplay(in: host.bounds),
      "the host produced no bitmap, so this row proved nothing")
    host.cacheDisplay(in: host.bounds, to: rep)
    let png: Data? = rep.representation(using: NSBitmapImageRep.FileType.png, properties: [:])
    return try #require(png, "the bitmap did not encode, so this row proved nothing")
  }

  // MARK: - The rainbow hairline on the recording pill

  @Test("the recording pill's hairline is painted differently once Reduce Motion is on")
  func rainbowHairlinePaintsDifferently() throws {
    let moving = try Self.pixels(OverlayCapsuleBackground(), reduceMotion: false)
    let still = try Self.pixels(OverlayCapsuleBackground(), reduceMotion: true)
    #expect(
      moving != still,
      "the capsule painted identically either way, so the setting reached no pixel")
  }

  @Test("the same capsule painted twice is identical, so a difference means the setting")
  func rainbowHairlineInstrumentIsDeterministic() throws {
    let first = try Self.pixels(OverlayCapsuleBackground(), reduceMotion: false)
    let second = try Self.pixels(OverlayCapsuleBackground(), reduceMotion: false)
    #expect(
      first == second,
      "two identical renders differed, so the row above cannot attribute a difference to anything")
  }

  // MARK: - The red hairline on the interruption pill

  @Test("the interruption pill's red hairline is painted differently once Reduce Motion is on")
  func distressHairlinePaintsDifferently() throws {
    let moving = try Self.pixels(DistressCapsuleBackground(), reduceMotion: false)
    let still = try Self.pixels(DistressCapsuleBackground(), reduceMotion: true)
    #expect(
      moving != still,
      "the distress capsule painted identically either way, so the setting reached no pixel")
  }

  @Test("the same interruption capsule painted twice is identical")
  func distressHairlineInstrumentIsDeterministic() throws {
    let first = try Self.pixels(DistressCapsuleBackground(), reduceMotion: false)
    let second = try Self.pixels(DistressCapsuleBackground(), reduceMotion: false)
    #expect(
      first == second,
      "two identical renders differed, so the row above cannot attribute a difference to anything")
  }

  // MARK: - The warning lips

  /// A third of the pulse's own 0.7 s period.
  ///
  /// The lips' distress pulse is driven by the WALL CLOCK, so it is proven by taking renders at
  /// different TIMES rather than by comparing the two settings at one instant — at one instant
  /// the pulse can be passing through the still value and the two would agree by coincidence.
  /// Three samples make "all three equal" the signal, which no single coincidence produces.
  private static let pulseSampleGap: TimeInterval = 0.23

  /// Each sample builds a NEW host with an explicit override, so this reaches neither live
  /// system-setting delivery nor a mounted `TimelineView` being removed and restored.
  private static func lipSamples(reduceMotion: Bool) throws -> [Data] {
    var out: [Data] = []
    for index in 0..<3 {
      // settle: elapsed time IS this row's independent variable, not a wait for work to finish.
      if index > 0 { Thread.sleep(forTimeInterval: pulseSampleGap) }
      out.append(
        try pixels(
          RainbowLipsIcon(size: 24, tone: .distress),
          reduceMotion: reduceMotion,
          size: CGSize(width: 24, height: 24)))
    }
    return out
  }

  @Test("the warning lips pulse over time while Reduce Motion is off")
  func warningLipsPulseWhenTheSettingIsOff() throws {
    let samples = try Self.lipSamples(reduceMotion: false)
    #expect(
      Set(samples).count > 1,
      "three renders spread across the pulse were identical, so the moving arm draws nothing")
  }

  @Test("the warning lips hold still once Reduce Motion is on")
  func warningLipsHoldStillWhenTheSettingIsOn() throws {
    let samples = try Self.lipSamples(reduceMotion: true)
    #expect(
      Set(samples).count == 1,
      "the lips changed across time with Reduce Motion on, so the pulse is still running")
  }

  // MARK: - Turning the setting OFF while the pill is on screen

  /// **Measured 2026-09-09: an off-screen `NSHostingView` does NOT advance a `repeatForever`.**
  /// Three renders 0.4 s apart of a capsule that has been breathing since it mounted are
  /// byte-identical, so "did the hairline start moving again" has no pixel answer in this
  /// process. That is why the rows below read the target opacity the view reports at the moment
  /// it arms or parks the loop, rather than reading paint like every other row in this suite.
  /// Whether the hairline visibly breathes is a Live UAT row and is claimed nowhere here.

  /// Holds the setting so a mounted pill can watch it change, the way the real environment does.
  @Observable final class MotionBox {
    var reduceMotion: Bool
    init(reduceMotion: Bool) { self.reduceMotion = reduceMotion }
  }

  final class TargetLog: @unchecked Sendable {
    private(set) var targets: [Double] = []
    func record(_ value: Double) { targets.append(value) }
  }

  /// A CONCRETE wrapper, never `AnyView`. `AnyView` can break SwiftUI's view identity, which
  /// would remount the capsule on the toggle and re-arm it for free — the exact defect this
  /// exists to catch would then pass.
  private struct ToggleHarness: View {
    let box: MotionBox
    let log: TargetLog
    var body: some View {
      OverlayCapsuleBackground(onGlowTarget: { log.record($0) })
        .environment(\.overlayReduceMotionOverride, box.reduceMotion)
        .frame(width: 200, height: 44)
    }
  }

  /// The interruption pill carries the identical mechanism, so it carries identical rows. One
  /// pill passing says nothing about the other: they are two `onChange` wirings, not one.
  private struct DistressToggleHarness: View {
    let box: MotionBox
    let log: TargetLog
    var body: some View {
      DistressCapsuleBackground(onGlowTarget: { log.record($0) })
        .environment(\.overlayReduceMotionOverride, box.reduceMotion)
        .frame(width: 200, height: 44)
    }
  }

  private static func distressTargetsAcrossToggle(
    startingReduced: Bool, thenReduced: Bool
  ) -> [Double] {
    let box = MotionBox(reduceMotion: startingReduced)
    let log = TargetLog()
    let host = NSHostingView(rootView: DistressToggleHarness(box: box, log: log))
    let size = CGSize(width: 200, height: 44)
    host.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()

    box.reduceMotion = thenReduced
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    return log.targets
  }

  private static func targetsAcrossToggle(startingReduced: Bool, thenReduced: Bool) -> [Double] {
    let box = MotionBox(reduceMotion: startingReduced)
    let log = TargetLog()
    let host = NSHostingView(rootView: ToggleHarness(box: box, log: log))
    let size = CGSize(width: 200, height: 44)
    host.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()

    box.reduceMotion = thenReduced
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    return log.targets
  }

  /// #2767 cloud review r1. Reduce Motion can be switched OFF while a pill is still mounted.
  /// Arming from `onAppear` runs once, so the hairline would sit at its dim starting value
  /// forever — dimmer than either state it is meant to have.
  @Test("turning Reduce Motion off re-arms the hairline without remounting the pill")
  func theGlowReArmsWhenTheSettingGoesOff() {
    let targets = Self.targetsAcrossToggle(startingReduced: true, thenReduced: false)
    #expect(
      targets.count == 2,
      "\(targets.count) glow decisions across the toggle, not two: it never saw the change")
    #expect(
      targets.last == 0.65,
      "last glow decision \(String(describing: targets.last)), not the bright endpoint: no re-arm")
  }

  /// The opposite direction, so a view that simply always arms cannot pass the row above.
  @Test("turning Reduce Motion on parks the hairline without remounting the pill")
  func theGlowParksWhenTheSettingGoesOn() {
    let targets = Self.targetsAcrossToggle(startingReduced: false, thenReduced: true)
    #expect(
      targets.count == 2,
      "the capsule reported \(targets.count) glow decisions across the toggle, not two")
    #expect(
      targets.last == 0.3,
      "last glow decision \(String(describing: targets.last)), not the dim endpoint")
  }

  @Test("turning Reduce Motion off re-arms the interruption pill without remounting it")
  func theDistressGlowReArmsWhenTheSettingGoesOff() {
    let targets = Self.distressTargetsAcrossToggle(startingReduced: true, thenReduced: false)
    #expect(targets.count == 2, "\(targets.count) glow decisions across the toggle, not two")
    #expect(
      targets.last == 0.6,
      "last glow decision \(String(describing: targets.last)), not the bright endpoint: no re-arm")
  }

  @Test("turning Reduce Motion on parks the interruption pill without remounting it")
  func theDistressGlowParksWhenTheSettingGoesOn() {
    let targets = Self.distressTargetsAcrossToggle(startingReduced: false, thenReduced: true)
    #expect(targets.count == 2, "\(targets.count) glow decisions across the toggle, not two")
    #expect(
      targets.last == 0.3,
      "last glow decision \(String(describing: targets.last)), not the dim endpoint")
  }

  // MARK: - What Reduce Motion must NOT change

  /// The lips are the pill's "I can hear you" signal. `OverlayMotion` records that removing it
  /// would leave a Reduce Motion user with a muted microphone nothing to distinguish a working
  /// take from a silent one, so this is a row about what the change must NOT have done. Since
  /// #5354 the bars hold still under Reduce Motion and glow with the voice instead.
  ///
  /// **Reads the committed animations, not pixels:** Core Animation's presentation frames are
  /// not reachable from an off-screen render, so the layer's own animation list is the evidence.
  @Test("the ordinary lips still answer the voice under Reduce Motion, by glowing")
  func ordinaryLipsStayAudioReactive() throws {
    let view = RainbowLipsLayerView(size: 24)
    view.apply(motion: .voice(AudioLevelSample(level: 1, capturedAt: 1)), reduceMotion: true)
    let bars = view.upperBars + view.lowerBars
    #expect(bars.count == 18)
    #expect(
      bars.allSatisfy { $0.animation(forKey: RainbowLipsLayerView.glowKey) != nil },
      "a loud reading lit no glow under Reduce Motion, so the lips went deaf")
    #expect(
      bars.allSatisfy { $0.animation(forKey: RainbowLipsLayerView.railKey) == nil },
      "a bar moved under Reduce Motion")
  }

  /// #2201 and #2435 already chose two ways for a hairline to hold still, and neither is about
  /// Reduce Motion. A pill that was still for one of those reasons must paint identically with
  /// the setting on or off, or this change has quietly taken over their decision.
  @Test("the hairlines that already held still are unmoved by the setting")
  func existingStillChoicesAreUnaffected() throws {
    let previewPill = OverlayCapsuleBackground(cornerStyle: .rounded, animatesGlow: true)
    let frozenCapsule = OverlayCapsuleBackground(cornerStyle: .capsule, animatesGlow: false)
    for still in [AnyView(previewPill), AnyView(frozenCapsule)] {
      let off = try Self.pixels(still, reduceMotion: false)
      let on = try Self.pixels(still, reduceMotion: true)
      #expect(off == on, "a hairline that was already still changed when Reduce Motion came on")
    }
  }

  // MARK: - First-run Setup lips and the spectrum wheel (#4528)

  private static func host(_ view: some View, size: CGSize) -> (NSHostingView<AnyView>, NSWindow) {
    let host = NSHostingView(rootView: AnyView(view.frame(width: size.width, height: size.height)))
    host.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    return (host, window)
  }

  /// The lips layer view inside a hosted Setup lips view.
  private static func lipsLayer(in view: NSView) -> RainbowLipsLayerView? {
    if let lips = view as? RainbowLipsLayerView { return lips }
    for child in view.subviews {
      if let lips = lipsLayer(in: child) { return lips }
    }
    return nil
  }

  /// Holds a Setup lips state and the setting so a mounted view can watch either change.
  @Observable final class LipsBox {
    var reduceMotion: Bool
    var state: SetupLipsState
    init(reduceMotion: Bool, state: SetupLipsState) {
      self.reduceMotion = reduceMotion
      self.state = state
    }
  }

  /// A CONCRETE wrapper, so the toggle reaches a mounted view instead of remounting it.
  private struct LipsHarness: View {
    let box: LipsBox
    var body: some View {
      SetupLipsView(state: box.state, size: 72, voiceSample: { .none })
        .environment(\.overlayReduceMotionOverride, box.reduceMotion)
    }
  }

  private static func mountedLips(_ box: LipsBox) throws -> (
    RainbowLipsLayerView, NSHostingView<AnyView>, NSWindow
  ) {
    let (host, window) = Self.host(LipsHarness(box: box), size: CGSize(width: 72, height: 72))
    let lips = try #require(Self.lipsLayer(in: host), "no lips layer view in the Setup lips")
    return (lips, host, window)
  }

  /// The calm wave: every bar carries the soft rail.
  private static func isCalm(_ lips: RainbowLipsLayerView) -> Bool {
    (lips.upperBars + lips.lowerBars).allSatisfy {
      $0.animation(forKey: RainbowLipsLayerView.softKey) != nil
    }
  }

  private static func refresh(_ host: NSView, _ window: NSWindow) {
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
  }

  private static func isStill(_ lips: RainbowLipsLayerView) -> Bool {
    (lips.upperBars + lips.lowerBars).allSatisfy { ($0.animationKeys() ?? []).isEmpty }
  }

  @Test("the Setup lips rest on the calm wave while Reduce Motion is off")
  func setupLipsMoveWhenTheSettingIsOff() throws {
    let (lips, _, _) = try Self.mountedLips(LipsBox(reduceMotion: false, state: .calm))
    #expect(Self.isCalm(lips), "the calm wave is not playing")
    #expect(lips.oneShotArmCount == 1, "the first appearance played more than the settle")
  }

  @Test("each model pick replays the ripple once; the same pick state never replays it")
  func setupLipsRippleOnEachPick() throws {
    let box = LipsBox(reduceMotion: false, state: .selection(changes: 0))
    let (lips, host, window) = try Self.mountedLips(box)
    #expect(lips.oneShotArmCount == 1)
    box.state = .selection(changes: 1)
    Self.refresh(host, window)
    #expect(lips.oneShotArmCount == 2, "the first pick did not ripple")
    Self.refresh(host, window)
    #expect(lips.oneShotArmCount == 2, "a redraw replayed the ripple")
    box.state = .selection(changes: 2)
    Self.refresh(host, window)
    #expect(lips.oneShotArmCount == 3, "a second pick did not replay the ripple")
    #expect(Self.isCalm(lips), "the ripple does not settle into the calm wave")
    box.state = .worked
    Self.refresh(host, window)
    #expect(lips.oneShotArmCount == 4, "it worked did not play its grin")
    #expect(try Self.lipsLayer(in: host) === lips, "the lips were remounted")
  }

  @Test("the Setup lips hold still as the logo once Reduce Motion is on")
  func setupLipsHoldStillWhenTheSettingIsOn() throws {
    let (lips, _, _) = try Self.mountedLips(LipsBox(reduceMotion: true, state: .calm))
    #expect(Self.isStill(lips), "the lips animate with Reduce Motion on")
    #expect(lips.upperBars.map(\.bounds.height) == [5, 8, 12, 9, 6, 9, 12, 8, 5].map { $0 * 72 / 64 })
  }

  @Test("turning Reduce Motion on and off stops and restarts the calm wave without remounting")
  func setupLipsFollowTheSettingBothWays() throws {
    let box = LipsBox(reduceMotion: false, state: .ripple(take: 1))
    let (lips, host, window) = try Self.mountedLips(box)
    #expect(Self.isCalm(lips))
    box.reduceMotion = true
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    #expect(Self.isStill(lips), "Reduce Motion on left the lips moving")
    box.reduceMotion = false
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    #expect(Self.isCalm(lips), "Reduce Motion off did not restart the calm wave")
    #expect(try Self.lipsLayer(in: host) === lips, "the lips were remounted")
  }

  @Test("Practice listening is the pill's voice; under Reduce Motion, the pill's glow")
  func practiceListeningIsThePillsVoice() throws {
    let moving = try Self.mountedLips(LipsBox(reduceMotion: false, state: .listening))
    #expect(moving.0.mode == .voice(reduceMotion: false))
    let reduced = try Self.mountedLips(LipsBox(reduceMotion: true, state: .listening))
    #expect(reduced.0.mode == .voice(reduceMotion: true))
    #expect(Self.isStill(reduced.0), "the glow armed a movement")
  }

  private struct WheelHarness: View {
    let box: MotionBox
    let log: TargetLog
    var body: some View {
      SpectrumWheelIcon(size: 24, onSpinTarget: { log.record($0) })
        .environment(\.overlayReduceMotionOverride, box.reduceMotion)
    }
  }

  @Test("turning Reduce Motion on stops the wheel, and off starts it again, without remounting")
  func wheelFollowsTheSettingBothWays() {
    let box = MotionBox(reduceMotion: false)
    let log = TargetLog()
    let (host, window) = Self.host(
      WheelHarness(box: box, log: log), size: CGSize(width: 24, height: 24))
    box.reduceMotion = true
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    box.reduceMotion = false
    host.layoutSubtreeIfNeeded()
    window.displayIfNeeded()
    #expect(log.targets == [360, 0, 360], "spin decisions across the two toggles: \(log.targets)")
  }

  @Test("the wheel's angle comes from the clock, and is a still 0 under Reduce Motion")
  func wheelAngleFollowsTheClock() {
    let start = Date(timeIntervalSinceReferenceDate: 1_000)
    let quarter = start.addingTimeInterval(SpectrumWheelIcon.turnSeconds / 4)
    let a = SpectrumWheelIcon.angle(at: start, reduceMotion: false)
    let b = SpectrumWheelIcon.angle(at: quarter, reduceMotion: false)
    #expect(abs(((b - a) + 360).truncatingRemainder(dividingBy: 360) - 90) < 0.001)
    #expect(SpectrumWheelIcon.angle(at: quarter, reduceMotion: true) == 0)
  }

  // MARK: - The policy, and the seam that lets these rows exist

  /// `showsAmbientLoop` needs no row of its own: every pixel and target row above reaches it
  /// through a real view, in both directions. `stateChange` does, because nothing else here
  /// constructs `RecordingOverlayView` — see the coverage note in this suite's header.
  @Test("the state-change helper returns an animation off, and nil on")
  func stateChangeFollowsTheSetting() {
    #expect(OverlayMotion.stateChange(.easeInOut(duration: 0.3), reduceMotion: false) != nil)
    #expect(OverlayMotion.stateChange(.easeInOut(duration: 0.3), reduceMotion: true) == nil)
  }

  /// The override above exists only because the system value is get-only. It is inert in the
  /// shipped app for one reason: **nothing sets it**. That is a property of the source, so it is
  /// asserted against the source rather than promised in a comment — if somebody wires it to a
  /// setting, a build flag or a debug menu, every pill silently stops reading the person's real
  /// macOS preference, and this row is what says so.
  @Test("no shipped code sets the override, so every real pill reads the system setting")
  func theOverrideIsInertInTheShippedApp() throws {
    let sources = RepoRoot.url.appending(path: "Sources")
    let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
    var unexpected: [String] = []
    var scanned = 0
    var declarations = 0
    while let url = files?.nextObject() as? URL {
      guard url.pathExtension == "swift" else { continue }
      scanned += 1
      let text = try String(contentsOf: url, encoding: .utf8)
      guard text.contains("overlayReduceMotionOverride") else { continue }
      for line in text.split(separator: "\n") where line.contains("overlayReduceMotionOverride") {
        let mention = line.trimmingCharacters(in: .whitespaces)
        // Prose about the key cannot set it.
        if mention.hasPrefix("///") || mention.hasPrefix("//") { continue }
        // Reading it is what every pill does. Only a WRITE would break the property.
        if mention.hasPrefix("@Environment(") { continue }
        // The declaration itself, and only in its own file. Skipping the WHOLE file — which an
        // earlier version of this row did — means a writer added beside the declaration passes,
        // which is exactly where somebody wiring this to a debug menu would put it.
        if url.lastPathComponent == "OverlayMotion.swift",
          mention == "var overlayReduceMotionOverride: Bool? {"
        {
          declarations += 1
          continue
        }
        unexpected.append("\(url.lastPathComponent): \(mention)")
      }
    }
    #expect(scanned > 0, "the sweep read no Swift files, so its silence means nothing")
    #expect(declarations == 1, "expected exactly one declaration, found \(declarations)")
    #expect(unexpected.isEmpty, "shipped code mentions the override unexpectedly: \(unexpected)")
  }
}
