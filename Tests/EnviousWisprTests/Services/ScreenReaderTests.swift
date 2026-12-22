import ApplicationServices
import Foundation
import Testing
import os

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
