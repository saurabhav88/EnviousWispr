import AppKit
import EnviousWisprServices
import SwiftUI
import Testing

@testable import EnviousWisprAppKit

@MainActor
@Suite("Setup shortcut", .tags(.productOutcome))
struct SetupShortcutTests {
  private let record = ShortcutBinding.keyboard(
    keyCode: ModifierKeyCodes.rightOption, modifiers: [])

  /// #4590. When this fails, the key screen shows only "Right ⌥" with no name in words, or puts
  /// a name under a chord or the fn key that does not match it.
  @Test("A named key held alone gets its name in words under the keycap; chords and fn do not")
  func keyNameUnderTheKeycap() {
    #expect(SetupShortcutScreen.keyName(record) == "Right Option")
    #expect(
      SetupShortcutScreen.keyName(.keyboard(keyCode: ModifierKeyCodes.leftCommand, modifiers: []))
        == "Left Command")
    #expect(
      SetupShortcutScreen.keyName(.keyboard(keyCode: ModifierKeyCodes.globe, modifiers: [])) == nil)
    #expect(
      SetupShortcutScreen.keyName(.keyboard(keyCode: 13, modifiers: [.control, .shift])) == nil)
  }

  /// #5459. When this fails, the "click me" ring ripples over the capture pulse or moves under
  /// Reduce Motion.
  @Test("The soft ring shows only at rest: never while capturing, never with Reduce Motion")
  func ringsOnlyAtRest() {
    #expect(SetupShortcutKeycap.showsRings(isCapturing: false, reduceMotion: false))
    #expect(SetupShortcutKeycap.showsRings(isCapturing: true, reduceMotion: false) == false)
    #expect(SetupShortcutKeycap.showsRings(isCapturing: false, reduceMotion: true) == false)
    #expect(SetupShortcutKeycap.showsRings(isCapturing: true, reduceMotion: true) == false)
  }

  /// #5459 mockup `.ring`. When this fails, the rings stop repeating, lose their 0.35 s stagger,
  /// keep running off screen or take clicks meant for the key.
  @Test("The two rings repeat every 3.2 s on the render server, 0.35 s apart, only on screen")
  func ringsRipple() throws {
    _ = NSApplication.shared
    let view = SetupKeyRingsView()
    view.frame = NSRect(
      x: 0, y: 0, width: ShortcutLayout.mainWidth, height: ShortcutLayout.mainHeight)
    #expect(view.hitTest(NSPoint(x: 10, y: 10)) == nil)
    #expect(view.rings.allSatisfy { $0.animation(forKey: SetupKeyRingsView.animationKey) == nil })

    let window = NSWindow(
      contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = view
    let first = try #require(
      view.rings[0].animation(forKey: SetupKeyRingsView.animationKey) as? CAAnimationGroup)
    let second = try #require(
      view.rings[1].animation(forKey: SetupKeyRingsView.animationKey) as? CAAnimationGroup)
    #expect(first.duration == 3.2)
    #expect(first.repeatCount == .infinity)
    #expect(abs(second.beginTime - first.beginTime - 0.35) < 1e-9)
    #expect(view.rings.allSatisfy { $0.opacity == 0 })
    let opacity = try #require(
      first.animations?.first { ($0 as? CAKeyframeAnimation)?.keyPath == "opacity" }
        as? CAKeyframeAnimation)
    #expect(opacity.values as? [Float] == [0.55, 0, 0])
    #expect(opacity.keyTimes == [0, 0.45, 1])
    let scaleY = try #require(
      first.animations?.first { ($0 as? CAKeyframeAnimation)?.keyPath == "transform.scale.y" }
        as? CAKeyframeAnimation)
    #expect(scaleY.values as? [CGFloat] == [1, 1.45, 1.45])

    window.contentView = nil
    #expect(view.rings.allSatisfy { $0.animation(forKey: SetupKeyRingsView.animationKey) == nil })
  }

  @Test("Holding and double-pressing the selected physical key earn their own checks")
  func rehearsal() throws {
    var rehearsal = SetupShortcutRehearsal()
    let right = ModifierKeyCodes.rightOption
    let left = ModifierKeyCodes.leftOption
    let rightDown = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x40)
    let leftDown = NSEvent.ModifierFlags(rawValue: NSEvent.ModifierFlags.option.rawValue | 0x20)
    let bothDown = rightDown.union(leftDown)

    #expect(rehearsal.handle(try modifier(left, leftDown, 1), binding: record) == false)
    #expect(rehearsal.handle(try modifier(right, bothDown, 2), binding: record))
    #expect(rehearsal.isDown)
    #expect(rehearsal.handle(try modifier(right, leftDown, 2.5), binding: record))
    #expect(rehearsal.isDown == false)
    #expect(rehearsal.triedHold)
    #expect(rehearsal.triedDoublePress == false)

    _ = rehearsal.handle(try modifier(right, rightDown, 3), binding: record)
    _ = rehearsal.handle(try modifier(right, [], 3.1), binding: record)
    _ = rehearsal.handle(try modifier(right, rightDown, 3.3), binding: record)
    #expect(rehearsal.triedDoublePress)
  }

  @Test("A chord releases when its main key comes up, and window loss cancels a partial gesture")
  func chord() throws {
    var rehearsal = SetupShortcutRehearsal()
    let binding = ShortcutBinding.keyboard(keyCode: 13, modifiers: [.control, .shift])
    #expect(
      rehearsal.handle(try key(.keyDown, flags: .control, time: 1), binding: binding) == false)
    #expect(
      rehearsal.handle(try key(.keyDown, flags: [.control, .shift], time: 2), binding: binding))
    rehearsal.interrupt()
    #expect(rehearsal.handle(try key(.keyUp, flags: [], time: 2.5), binding: binding) == false)
    #expect(rehearsal.triedHold == false)
    #expect(
      rehearsal.handle(try key(.keyDown, flags: [.control, .shift], time: 3), binding: binding))
    #expect(rehearsal.handle(try key(.keyUp, flags: [], time: 3.5), binding: binding))
    #expect(rehearsal.triedHold)
    #expect(rehearsal.isDown == false)
  }

  @Test("The key window gives production hotkeys back on losing focus and when Setup advances")
  func windowLifetime() {
    _ = NSApplication.shared
    let input = SetupShortcutInput.WindowInput()
    let monitor = Monitor()
    var hotkeys: [String] = []
    var interrupts = 0
    let window = KeyWindow(
      contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
    input.configure(
      monitor: monitor, suspend: { hotkeys.append("suspend") },
      resume: { hotkeys.append("resume") }, onInterrupted: { interrupts += 1 },
      onEvent: { _ in false })
    #expect(hotkeys.isEmpty)
    window.contentView = input
    #expect(hotkeys == ["suspend"])
    NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
    #expect(hotkeys == ["suspend", "resume"])
    #expect(interrupts == 1)
    NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
    input.finish()
    window.contentView = nil
    #expect(hotkeys == ["suspend", "resume", "suspend", "resume"])
    #expect(monitor.installs == 2)
    #expect(monitor.removals == 2)
  }

  private final class KeyWindow: NSWindow {
    override var isKeyWindow: Bool { true }
  }

  private final class Monitor: SetupShortcutMonitoring {
    var installs = 0
    var removals = 0

    func install(in window: NSWindow, handling: @escaping @MainActor (NSEvent) -> Bool) -> Any? {
      installs += 1
      return installs
    }

    func remove(_ token: Any) { removals += 1 }
  }

  @Test("The shortcut screen renders in light, dark and Reduce Motion")
  func renders() throws {
    _ = NSApplication.shared
    let folder = RepoRoot.url.appending(path: "build/design-render")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let variants: [(String, ColorScheme, Bool)] = [
      ("light", .light, false), ("dark", .dark, false), ("reduce-motion", .light, true),
    ]
    for (name, scheme, reduceMotion) in variants {
      let size = CGSize(width: SetupLayout.windowWidth, height: SetupLayout.contentHeight)
      let host = NSHostingView(
        rootView: SetupShortcutScreen(
          binding: record, changeShortcut: { _ in nil },
          onContinue: {}, onBack: {}
        )
        .environment(\.overlayReduceMotionOverride, reduceMotion)
        .padding(SetupLayout.contentPadding)
        .frame(width: size.width, height: size.height)
        .background(Color.obCardBg)
        .environment(\.colorScheme, scheme)
      )
      host.frame = NSRect(origin: .zero, size: size)
      host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
      let window = NSWindow(
        contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
      window.appearance = host.appearance
      window.contentView = host
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: rep)
      #expect(rep.size == size)
      let data = try #require(rep.representation(using: .png, properties: [:]))
      try data.write(to: folder.appending(path: "setup-shortcut-\(name).png"))
    }
    // The key row's three faces side by side (at rest, under the pointer, chosen), so the
    // hover can be judged without a live pointer.
    for scheme in [ColorScheme.light, .dark] {
      let size = CGSize(width: 220, height: 80)
      let host = NSHostingView(
        rootView: HStack(spacing: 16) {
          SetupShortcutKey.control.face(selected: false)
          SetupShortcutKey.control.face(selected: false, hovering: true)
          SetupShortcutKey.rightOption.face(selected: true)
        }
        .frame(width: size.width, height: size.height)
        .background(Color.obCardBg)
        .environment(\.colorScheme, scheme)
      )
      host.frame = NSRect(origin: .zero, size: size)
      host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
      let window = NSWindow(
        contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
      window.appearance = host.appearance
      window.contentView = host
      host.layoutSubtreeIfNeeded()
      window.displayIfNeeded()
      let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
      host.cacheDisplay(in: host.bounds, to: rep)
      let data = try #require(rep.representation(using: .png, properties: [:]))
      let name = scheme == .dark ? "dark" : "light"
      try data.write(to: folder.appending(path: "setup-shortcut-key-faces-\(name).png"))
    }
  }

  private func modifier(_ code: UInt16, _ flags: NSEvent.ModifierFlags, _ time: TimeInterval)
    throws -> NSEvent
  {
    try #require(
      NSEvent.keyEvent(
        with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: time,
        windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
        isARepeat: false, keyCode: code))
  }

  private func key(_ type: NSEvent.EventType, flags: NSEvent.ModifierFlags, time: TimeInterval)
    throws -> NSEvent
  {
    try #require(
      NSEvent.keyEvent(
        with: type, location: .zero, modifierFlags: flags, timestamp: time,
        windowNumber: 0, context: nil, characters: "w", charactersIgnoringModifiers: "w",
        isARepeat: false, keyCode: 13))
  }
}
