import ApplicationServices
import Foundation
import Testing
import os

@testable import EnviousWisprPipeline
@testable import EnviousWisprPostProcessing
@testable import EnviousWisprServices

/// #5556: when this fails, the app looks at a screen the user told it to leave alone, or an ordinary
/// text box is treated as an email.
@MainActor
@Suite("What the app may see of the screen (#5556)", .tags(.productOutcome))
struct ScreenReaderTests {
  /// A made-up screen. Every question about it is counted.
  private final class Screen: @unchecked Sendable {
    let requests = OSAllocatedUnfairLock(initialState: [String]())
    var isTrusted = true
    var isSecureInputOn = false
    var subrole: (AXError, CFTypeRef?) = (.noValue, nil)
    var role = "AXTextArea"
    var isSettable = false
    var page: String?
    /// Holds the read at its first question until the test lets go.
    var gate: DispatchSemaphore?

    nonisolated(unsafe) static let box = AXUIElementCreateApplication(101)
    nonisolated(unsafe) static let web = AXUIElementCreateApplication(102)

    var system: ScreenReader.System {
      ScreenReader.System(
        isTrusted: { self.isTrusted },
        isSecureInputOn: { self.isSecureInputOn },
        focusedElement: { _, _ in
          self.requests.withLock { $0.append("focus") }
          self.gate?.wait()
          return Self.box
        },
        attribute: { element, name, _ in
          self.requests.withLock { $0.append(name) }
          let isBox = CFEqual(element, Self.box)
          switch name {
          case kAXSubroleAttribute: return self.subrole
          case kAXRoleAttribute: return (.success, (isBox ? self.role : "AXWebArea") as CFString)
          case kAXParentAttribute where isBox && self.page != nil: return (.success, Self.web)
          case kAXURLAttribute where !isBox:
            return (.success, self.page.flatMap(URL.init(string:)) as CFTypeRef?)
          default: return (.noValue, nil)
          }
        },
        isSettable: { _, _, _ in self.isSettable },
        lineEdges: { _ in nil },
        wait: { _ in })
    }
  }

  private static func target(_ bundleID: String?, remote: Bool = false) -> ScreenReader.Target {
    ScreenReader.Target(pid: 1, bundleID: bundleID, isRemoteDesktop: remote)
  }

  private static func read(
    _ screen: Screen, in bundleID: String = "com.google.Chrome"
  ) async -> ScreenReader {
    let reader = ScreenReader(system: screen.system)
    await reader.begin(target(bundleID), enabled: true, skippedApps: [])?.value
    return reader
  }

  @Test("Nothing is asked of a screen that is off limits")
  func refusesBeforeAsking() async {
    let mail = Self.target("com.apple.mail")
    let cases: [(String, ScreenReader.Target?, Bool, [String], (Screen) -> Void, ScreenReader.Outcome)] =
      [
        ("switch off", mail, false, [], { _ in }, .off),
        ("no permission", mail, true, [], { $0.isTrusted = false }, .noAccess),
        ("skipped app", mail, true, ["COM.apple.Mail"], { _ in }, .skipped),
        ("password app", Self.target("com.1password.1password"), true, [], { _ in }, .skipped),
        ("our own app", Self.target("com.enviouswispr.app"), true, [], { _ in }, .skipped),
        ("remote desktop", Self.target("com.x.y", remote: true), true, [], { _ in }, .skipped),
        ("password entry", mail, true, [], { $0.isSecureInputOn = true }, .skipped),
        ("unknown app", Self.target(nil), true, [], { _ in }, .unreadable),
        ("no app", nil, true, [], { _ in }, .unreadable),
      ]
    for (name, target, enabled, skipped, change, expected) in cases {
      let screen = Screen()
      change(screen)
      let reader = ScreenReader(system: screen.system)
      await reader.begin(target, enabled: enabled, skippedApps: skipped)?.value
      #expect(reader.outcome == expected, "\(name)")
      #expect(screen.requests.withLock { $0 } == [], "\(name)")
      #expect(!reader.isMailBody(Screen.box), "\(name)")
    }
  }

  @Test("A password box, or a box that may be one, is asked nothing more")
  func stopsAtAPasswordBox() async {
    for subrole: (AXError, CFTypeRef?) in [
      (.success, kAXSecureTextFieldSubrole as CFString), (.cannotComplete, nil),
    ] {
      let screen = Screen()
      screen.subrole = subrole
      let reader = await Self.read(screen, in: "com.apple.mail")
      #expect(reader.outcome == .skipped)
      #expect(screen.requests.withLock { $0 } == ["focus", kAXSubroleAttribute])
    }
  }

  @Test("The message box is an email, in a mail app and on a mail page")
  func findsTheMessage() async {
    let cases: [(app: String, role: String, settable: Bool, page: String?, isMail: Bool)] = [
      ("com.apple.mail", "AXWebArea", true, nil, true),
      ("com.apple.mail", "AXWebArea", false, nil, false),
      ("com.apple.mail", "AXTextField", true, nil, false),
      ("com.microsoft.Outlook", "AXTextArea", true, nil, true),
      ("com.google.Chrome", "AXTextArea", true, "https://mail.google.com/mail/u/0/#inbox", true),
      ("com.google.Chrome", "AXTextField", true, "https://mail.google.com/mail/u/0/#inbox", false),
      ("com.google.Chrome", "AXTextArea", true, "https://mail.google.com/mail/u/0/#chat/x", false),
      ("com.google.Chrome", "AXTextArea", true, "https://mail.google.com.example.com/mail", false),
      ("org.mozilla.firefox", "AXTextArea", true, "https://outlook.office.com/mail/", true),
      ("org.mozilla.firefox", "AXTextArea", true, "https://outlook.office.com/calendar/", false),
      ("com.apple.Safari", "AXTextArea", true, "https://docs.google.com/document/d/1", false),
      ("com.tinyspeck.slackmacgap", "AXTextArea", true, nil, false),
    ]
    for item in cases {
      let screen = Screen()
      (screen.role, screen.isSettable, screen.page) = (item.role, item.settable, item.page)
      let reader = await Self.read(screen, in: item.app)
      #expect(reader.outcome == .ready, "\(item)")
      #expect(reader.isMailBody(Screen.box) == item.isMail, "\(item)")
      #expect(!reader.isMailBody(Screen.web), "another box, \(item)")
    }
  }

  @Test("A slow answer is not used, and a late one never reaches the next dictation")
  func neverWaits() async {
    let screen = Screen()
    let gate = DispatchSemaphore(value: 0)
    screen.gate = gate
    let reader = ScreenReader(system: screen.system)
    let read = reader.begin(Self.target("com.apple.mail"), enabled: true, skippedApps: [])
    #expect(reader.outcome == .late)
    #expect(!reader.isMailBody(Screen.box))
    reader.end()
    gate.signal()
    await read?.value
    #expect(!reader.isMailBody(Screen.box))
    // None when the take ended before the read had started.
    #expect(screen.requests.withLock { $0.count } <= 1, "the old read asks nothing more")
  }

  /// A window with file names in it. 101 is the text box, 110 the part around it, which also lists itself.
  private static let window: [pid_t: (answers: [String: CFTypeRef], children: [pid_t])] = {
    func at(_ y: CGFloat) -> CFTypeRef {
      var point = CGPoint(x: 10, y: y)
      return AXValueCreate(.cgPoint, &point)!
    }
    var size = CGSize(width: 100, height: 100)
    let small: CFTypeRef = AXValueCreate(.cgSize, &size)!
    size = CGSize(width: 800, height: 600)
    let large: CFTypeRef = AXValueCreate(.cgSize, &size)!
    let (group, root) = (AXUIElementCreateApplication(110), AXUIElementCreateApplication(120))
    func text(_ value: String, y: CGFloat = 10) -> [String: CFTypeRef] {
      [
        kAXRoleAttribute: kAXStaticTextRole as CFString, kAXValueAttribute: value as CFString,
        kAXPositionAttribute: at(y), kAXSizeAttribute: small,
      ]
    }
    return [
      101: (
        [
          kAXRoleAttribute: kAXTextAreaRole as CFString, kAXParentAttribute: group,
          kAXWindowAttribute: root,
        ], []
      ),
      110: ([kAXRoleAttribute: kAXGroupRole as CFString, kAXParentAttribute: root],
        [101, 110, 111, 112, 113]),
      111: (text("SessionStore.swift"), []),
      112: (
        text("SecretToken").merging([
          kAXRoleAttribute: kAXTextFieldRole as CFString,
          kAXSubroleAttribute: kAXSecureTextFieldSubrole as CFString,
        ]) { $1 }, []
      ),
      113: (text("ScrolledAway", y: 5_000), []),
      120: (
        [
          kAXRoleAttribute: kAXWindowRole as CFString, kAXTitleAttribute: "token_budget.swift" as CFString,
          kAXPositionAttribute: at(0), kAXSizeAttribute: large,
        ], [110]
      ),
    ]
  }()

  /// `screen` with that window around its text box. `onWindow` runs at the first question about it.
  private static func withWindow(
    _ screen: Screen, onWindow: @escaping @Sendable () -> Void = {}
  ) -> ScreenReader.System {
    nonisolated(unsafe) let window = Self.window
    @Sendable func id(_ element: AXUIElement) -> pid_t {
      var id: pid_t = 0
      AXUIElementGetPid(element, &id)
      return id
    }
    var system = screen.system
    system.values = { element, names, _ in
      if names == [kAXWindowAttribute] { onWindow() }
      let id = id(element)
      screen.requests.withLock { $0 += names.map { "\(id) \($0)" } }
      return names.map { window[id]?.answers[$0] }
    }
    system.list = { element, _, part, _ in
      Array((window[id(element)]?.children ?? []).dropFirst(part.lowerBound).prefix(part.count))
        .map(AXUIElementCreateApplication)
    }
    return system
  }

  @Test(
    "The file names come from what the window shows, and a password in it is never asked for",
    arguments: [("com.microsoft.VSCode", true), ("com.microsoft.Outlook", true), ("com.google.Chrome", false)])
  func readsTheNamesInTheWindow(app: String, readsMail: Bool) async throws {
    let screen = Screen()
    let reader = ScreenReader(system: Self.withWindow(screen))
    await reader.begin(Self.target(app), enabled: true, readsMail: readsMail, skippedApps: [])?.value

    let names = try #require(reader.fileNames)
    let requests = screen.requests.withLock { $0 }
    #expect(requests.contains("111 \(kAXValueAttribute)"), "the control: this text is asked for")
    for hidden in ["112", "113"] {
      for text in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
        #expect(!requests.contains("\(hidden) \(text)"))
      }
    }
    #expect(names.edits(in: "Open session store dot swift").map(\.shown) == ["SessionStore.swift"])
    reader.settingsChanged(enabled: false, skippedApps: [])
    #expect(reader.fileNames == nil && !reader.isBox(Screen.box))
  }

  @Test("The file names of an ended dictation never reach the next one")
  func dropsLateNames() async {
    let gate = DispatchSemaphore(value: 0)
    let (asked, ask) = AsyncStream.makeStream(of: Void.self)
    let reader = ScreenReader(
      system: Self.withWindow(Screen()) {
        ask.yield()
        gate.wait()
      })
    let read = reader.begin(Self.target("com.microsoft.VSCode"), enabled: true, skippedApps: [])
    for await _ in asked { break }
    #expect(reader.outcome == .ready && reader.fileNames == nil)
    reader.end()
    gate.signal()
    await read?.value
    #expect(reader.fileNames == nil)
  }

  @Test("Turning the switch off or skipping the app also ends the dictation in progress")
  func settingsReachTheTake() async {
    let off = await Self.read(Screen(), in: "com.apple.mail")
    #expect(off.isMailBody(Screen.box))
    off.settingsChanged(enabled: false, skippedApps: [])
    #expect(off.outcome == .off && !off.isMailBody(Screen.box))

    let skipped = await Self.read(Screen(), in: "com.apple.mail")
    skipped.settingsChanged(enabled: true, skippedApps: ["com.apple.mail"])
    #expect(skipped.outcome == .skipped && !skipped.isMailBody(Screen.box))
  }
}
