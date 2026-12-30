import ApplicationServices
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprServices

/// A remote window must not monopolize evidence reads and hide the user's next call (#4127).
@Suite("Call evidence AX reads", .tags(.productOutcome))
struct CallEvidenceReaderTests {
  typealias Reader = CallEvidenceReader

  /// AX handles are local stand-ins. Every message goes to these closures, never to an app.
  final class Fixture {
    let window = AXUIElementCreateApplication(70_001)
    let page = AXUIElementCreateApplication(70_002)
    let heading = AXUIElementCreateApplication(80_001)
    let leave = AXUIElementCreateApplication(80_002)
    let pid: Int32 = 70_000
    var instant = ContinuousClock.now
    var requireExactTimeout = true
    var timeouts: [ObjectIdentifier: Float] = [:]
    var issued: [Float] = []
    var refused: [String] = []
    var messages: [String] = []
    var refuseSetup = false
    var identifier: String? = "zm.meeting.window.main"
    var title: String?
    var pageURL: String? = "https://meet.google.com/abc-defg-hij"
    var document: String?
    var meetHeading: String?
    var meetHeadingLevel: Reader.CopyResult = .value(NSNumber(value: 1))
    var leaveTitle: String?
    var leaveDescription: String?
    var ownerPID: Int32? = 70_000
    var ownerUnambiguous = true
    var ownerBundle = "com.google.Chrome"
    var ownerBirth: UInt64 = 100
    lazy var windows: [AXUIElement] = [window]
    var response: ((Fixture, AXUIElement, String) -> Reader.CopyResult?)?

    var access: Reader.Access {
      Reader.Access(
        now: { self.instant },
        setTimeout: { element, seconds in
          self.issued.append(seconds)
          guard self.refuseSetup == false else { return .cannotComplete }
          self.timeouts[ObjectIdentifier(element)] = seconds
          return .success
        },
        read: { element, attribute in self.read(element, attribute) },
        wake: { _, _ in
          AccessibilityWake.Report(
            roleError: .success, roleReadExhausted: false, manual: false, manualEnabled: false)
        },
        regularTeamsPIDs: { [self.pid] }, isTrusted: { true },
        appOwner: { _, _ in self.ownerPID.map { (pid: $0, unambiguous: self.ownerUnambiguous) } },
        appRun: { pid in
          .init(
            pid: pid, bundleIdentifier: self.ownerBundle, birthSeconds: self.ownerBirth,
            birthMicroseconds: 1)
        })
    }

    func read(_ element: AXUIElement, _ attribute: CFString) -> Reader.CopyResult {
      // Record every attempted message, including one the transport refuses for missing setup.
      let name = attribute as String
      messages.append(name)
      // Consume the installed allowance: a later message on this same handle must refresh it.
      let allowance = timeouts.removeValue(forKey: ObjectIdentifier(element))
      if requireExactTimeout, allowance == nil {
        refused.append(attribute as String)
        return .failed
      }
      if let replacement = response?(self, element, name) { return replacement }
      switch name {
      case "AXWindows": return .value(windows as CFArray)
      case "AXFocusedWindow": return .value(window)
      case "AXIdentifier": return identifier.map { .value($0 as CFString) } ?? .missing
      case "AXTitle":
        let text =
          CFEqual(element, heading) ? meetHeading : CFEqual(element, leave) ? leaveTitle : title
        return text.map { .value($0 as CFString) } ?? .missing
      case "AXDescription":
        return CFEqual(element, leave)
          ? leaveDescription.map { .value($0 as CFString) } ?? .missing : .missing
      case "AXValue": return CFEqual(element, heading) ? meetHeadingLevel : .missing
      case "AXRole":
        let role =
          CFEqual(element, heading)
          ? "AXHeading"
          : CFEqual(element, leave) ? "AXButton" : CFEqual(element, page) ? "AXWebArea" : "AXWindow"
        return .value(role as CFString)
      case "AXChildren":
        if CFEqual(element, window) { return .value([page] as CFArray) }
        if CFEqual(element, page) {
          var children: [AXUIElement] = []
          if meetHeading != nil { children.append(heading) }
          if leaveTitle != nil || leaveDescription != nil { children.append(leave) }
          return children.isEmpty ? .missing : .value(children as CFArray)
        }
        return .missing
      case "AXURL": return pageURL.map { .value($0 as CFString) } ?? .missing
      case "AXDocument": return document.map { .value($0 as CFString) } ?? .missing
      default: return .missing
      }
    }
  }

  private func zoomHomeFixture() -> (fixture: Fixture, containers: [AXUIElement]) {
    let fixture = Fixture()
    fixture.identifier = nil
    fixture.ownerBundle = "us.zoom.xos"
    fixture.pageURL = "https://new-home-page.localhost/index.html#/home"
    fixture.leaveTitle = "Meet"
    fixture.leaveDescription = "Meet"
    let containers = (0..<4).map { AXUIElementCreateApplication(Int32(81_000 + $0)) }
    let roles = ["AXSplitGroup", "AXGroup", "AXGroup", "AXScrollArea"]
    fixture.response = { f, element, attribute in
      if CFEqual(element, f.window) {
        switch attribute {
        case "AXSubrole": return .value("AXStandardWindow" as CFString)
        case "AXMinimized": return .value(kCFBooleanFalse)
        case "AXChildren": return .value([containers[0]] as CFArray)
        default: return nil
        }
      }
      if let index = containers.firstIndex(where: { CFEqual($0, element) }) {
        switch attribute {
        case "AXRole": return .value(roles[index] as CFString)
        case "AXChildren":
          return .value([index + 1 < containers.count ? containers[index + 1] : f.page] as CFArray)
        default: return .missing
        }
      }
      if CFEqual(element, f.page), attribute == "AXURL" {
        return .value(URL(string: f.pageURL!)! as NSURL)
      }
      return nil
    }

    return (fixture, containers)
  }

  @Test(
    "A positively scoped Zoom Home after Leave proves the tracked local call ended",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4142"))
  func zoomScopedHomeEndsLocalCall() {
    let (fixture, _) = zoomHomeFixture()
    #expect(
      Reader.callWindowSnapshot(family: .zoom, appPID: fixture.pid, access: fixture.access)
        == .init(startEvidence: .none, continuity: .ended(family: .zoom, room: "pid-70000")))
    let attributed = Reader.snapshot(
      for: .callWindow(.zoom), holderPID: fixture.pid, access: fixture.access)
    #expect(attributed.continuity == .ended(family: .zoom, room: "pid-70000"))
    #expect(attributed.owner?.bundleIdentifier == "us.zoom.xos")
    #expect(fixture.refused.isEmpty)
    #expect(fixture.issued.allSatisfy { $0 > 0 && $0 <= 0.25 })
  }

  @Test(
    "Observed Zoom Home chrome permits a readable empty-role sibling, never unreadable or unsafe scope",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4142"),
    arguments: ["observed", "unreadable", "sheet", "webRoot"])
  func zoomHomeObservedEmptyRoleSibling(condition: String) {
    let (fixture, containers) = zoomHomeFixture()
    // Real Home capture, 2026-10-30: all 20 direct window-child roles, in order.
    let roles = [
      "", "AXButton", "AXButton", "AXButton", "AXButton", "AXButton", "AXButton",
      "AXButton", "AXButton", "AXButton", "AXGroup", "AXButton", "AXStaticText", "AXUnknown",
      "AXUnknown", "AXButton", "AXSplitGroup", "AXButton", "AXButton", "AXButton",
    ]
    let siblings = roles.indices.map { index in
      index == 16 ? containers[0] : AXUIElementCreateApplication(Int32(82_000 + index))
    }
    let emptyWebChild = AXUIElementCreateApplication(83_000)
    let base = fixture.response
    fixture.response = { f, element, attribute in
      if CFEqual(element, f.window), attribute == "AXChildren" {
        return .value(siblings as CFArray)
      }
      if let index = siblings.firstIndex(where: { CFEqual($0, element) }), index != 16,
        attribute == "AXRole"
      {
        if index == 0, condition == "unreadable" { return .failed }
        return .value((condition == "sheet" && index == 1 ? "AXSheet" : roles[index]) as CFString)
      }
      if condition == "webRoot" {
        if CFEqual(element, f.page), attribute == "AXChildren" {
          return .value([f.leave, emptyWebChild] as CFArray)
        }
        if CFEqual(element, emptyWebChild), attribute == "AXRole" { return .value("" as CFString) }
      }
      return base?(f, element, attribute)
    }
    let expected: Reader.Continuity =
      condition == "observed" ? .ended(family: .zoom, room: "pid-70000") : .unknown
    #expect(
      Reader.callWindowSnapshot(family: .zoom, appPID: fixture.pid, access: fixture.access)
        .continuity == expected)
    #expect(fixture.refused.isEmpty)
  }

  @Test(
    "Scoped Zoom Home accepts the observed URL bridge without borrowing a title",
    arguments: [true, false])
  func zoomHomeURLBridge(nativeURL: Bool) {
    let (fixture, _) = zoomHomeFixture()
    let base = fixture.response
    fixture.response = { f, element, attribute in
      if CFEqual(element, f.page), attribute == "AXURL" {
        return nativeURL
          ? .value(URL(string: f.pageURL!)! as NSURL) : .value(f.pageURL! as CFString)
      }
      return base?(f, element, attribute)
    }
    #expect(
      Reader.callWindowSnapshot(family: .zoom, appPID: fixture.pid, access: fixture.access)
        .continuity == .ended(family: .zoom, room: "pid-70000"))
  }

  @Test(
    "Live Zoom proof wins Home while extra or masked windows cannot establish end",
    arguments: [
      "main", "leave", "leaveTitle", "back", "extra", "duplicateWindow", "dialog", "minimized",
      "nonBoolean",
    ])
  func zoomHomeLiveAndWindowContradictions(condition: String) {
    let (fixture, _) = zoomHomeFixture()
    let base = fixture.response
    switch condition {
    case "main": fixture.identifier = "zm.meeting.window.main"
    case "leave", "leaveTitle":
      fixture.identifier = "zm.meeting.window.leave"
      if condition == "leaveTitle" { fixture.title = "Zoom Meeting" }
    case "back":
      fixture.leaveTitle = "Back to meeting"
      fixture.leaveDescription = "Back to meeting"
    case "extra": fixture.windows.append(AXUIElementCreateApplication(82_500))
    case "duplicateWindow": fixture.windows.append(fixture.window)
    default: break
    }
    fixture.response = { f, element, attribute in
      if CFEqual(element, f.window) {
        if condition == "dialog", attribute == "AXSubrole" {
          return .value("AXSystemDialog" as CFString)
        }
        if condition == "minimized", attribute == "AXMinimized" { return .value(kCFBooleanTrue) }
        if condition == "nonBoolean", attribute == "AXMinimized" {
          return .value(NSNumber(value: 0))
        }
      }
      return base?(f, element, attribute)
    }
    let value = Reader.callWindowSnapshot(
      family: .zoom, appPID: fixture.pid, access: fixture.access)
    #expect(
      value.continuity
        == (["main", "leave", "leaveTitle", "back"].contains(condition)
          ? .ongoing(family: .zoom, room: "pid-70000") : .unknown))
    #expect(fixture.refused.isEmpty)
  }

  @Test(
    "Zoom Home never borrows a label from unsupported scope or malformed metadata",
    arguments: [
      "wrongRoute", "wrongOrigin", "query", "port", "encodedHost", "encodedPath", "encodedFragment",
      "nestedLabel", "nonButton", "mismatch",
      "missingDescription", "malformedIdentifier", "wrongRootRole", "duplicateButton", "extraRoot",
    ])
  func zoomHomeUnsupportedScopes(condition: String) {
    let (fixture, containers) = zoomHomeFixture()
    let base = fixture.response
    if condition == "wrongRoute" {
      fixture.pageURL = "https://new-home-page.localhost/index.html#/chat"
    }
    if condition == "wrongOrigin" {
      fixture.pageURL = "https://new-home-page.localhost.example/index.html#/home"
    }
    if condition == "query" {
      fixture.pageURL = "https://new-home-page.localhost/index.html?other=1#/home"
    }
    if condition == "port" {
      fixture.pageURL = "https://new-home-page.localhost:443/index.html#/home"
    }
    if condition == "encodedHost" {
      fixture.pageURL = "https://new%2Dhome-page.localhost/index.html#/home"
    }
    if condition == "encodedPath" {
      fixture.pageURL = "https://new-home-page.localhost/%69ndex.html#/home"
    }
    if condition == "encodedFragment" {
      fixture.pageURL = "https://new-home-page.localhost/index.html#%2Fhome"
    }
    if condition == "mismatch" { fixture.leaveDescription = "Back to meeting" }
    if condition == "missingDescription" { fixture.leaveDescription = nil }
    fixture.response = { f, element, attribute in
      if condition == "malformedIdentifier", CFEqual(element, f.window), attribute == "AXIdentifier"
      {
        return .value(NSNumber(value: 7))
      }
      if condition == "wrongRootRole", CFEqual(element, f.page), attribute == "AXRole" {
        return .value("AXGroup" as CFString)
      }
      if condition == "nonButton", CFEqual(element, f.leave), attribute == "AXRole" {
        return .value("AXStaticText" as CFString)
      }
      if condition == "nestedLabel", CFEqual(element, f.page), attribute == "AXChildren" {
        return .value([f.heading] as CFArray)
      }
      if condition == "extraRoot", CFEqual(element, containers.last!), attribute == "AXChildren" {
        return .value([f.page, f.heading] as CFArray)
      }
      if condition == "duplicateButton", CFEqual(element, f.page), attribute == "AXChildren" {
        return .value([f.leave, f.heading] as CFArray)
      }
      if CFEqual(element, f.heading) {
        if attribute == "AXRole" {
          return .value((condition == "duplicateButton" ? "AXButton" : "AXWebArea") as CFString)
        }
        if attribute == "AXTitle" || attribute == "AXDescription" {
          return .value("Meet" as CFString)
        }
        if attribute == "AXURL" { return .value(f.pageURL! as CFString) }
        if attribute == "AXChildren" { return .value([f.leave] as CFArray) }
      }
      return base?(f, element, attribute)
    }
    #expect(
      Reader.callWindowSnapshot(family: .zoom, appPID: fixture.pid, access: fixture.access)
        .continuity == .unknown)
    #expect(fixture.refused.isEmpty)
  }

  @Test(
    "Readable old Zoom controls and roots cannot survive detachment or identity changes",
    arguments: [
      "detachedControl", "replacedControl", "replacedRoot", "reparentedPath", "labelChanged",
      "rootURLChanged", "windowSet", "sourceRun",
    ])
  func zoomHomeRevalidatesCurrentMembership(condition: String) {
    let (fixture, containers) = zoomHomeFixture()
    let base = fixture.response
    var childrenReads = 0
    var urlReads = 0
    var windowReads = 0
    var titleReads = 0
    fixture.response = { f, element, attribute in
      if attribute == "AXWindows" {
        windowReads += 1
        if condition == "windowSet", windowReads > 1 { return .value([f.heading] as CFArray) }
      }
      if CFEqual(element, f.page), attribute == "AXURL" {
        urlReads += 1
        if condition == "sourceRun", urlReads == 1 { f.ownerBirth += 1 }
        if condition == "rootURLChanged", urlReads > 2 {
          return .value("https://new-home-page.localhost/index.html#/chat" as CFString)
        }
      }
      if condition == "labelChanged", CFEqual(element, f.leave), attribute == "AXTitle" {
        titleReads += 1
        if titleReads > 1 {
          f.leaveTitle = "Back to meeting"
          f.leaveDescription = "Back to meeting"
        }
      }
      if ["detachedControl", "replacedControl"].contains(condition), CFEqual(element, f.page),
        attribute == "AXChildren"
      {
        childrenReads += 1
        if childrenReads > 1 {
          return .value((condition == "detachedControl" ? [] : [f.heading]) as CFArray)
        }
      }
      if condition == "replacedRoot", CFEqual(element, containers.last!), attribute == "AXChildren"
      {
        childrenReads += 1
        if childrenReads > 1 { return .value([f.heading] as CFArray) }
      }
      if condition == "reparentedPath", CFEqual(element, containers[0]), attribute == "AXChildren" {
        childrenReads += 1
        if childrenReads > 1 { return .value([f.heading] as CFArray) }
      }
      if CFEqual(element, f.heading) {
        switch attribute {
        case "AXRole":
          return .value(
            (condition == "replacedRoot"
              ? "AXWebArea" : condition == "reparentedPath" ? "AXGroup" : "AXButton") as CFString)
        case "AXURL": return .value(f.pageURL! as CFString)
        case "AXTitle", "AXDescription": return .value("Meet" as CFString)
        case "AXChildren":
          return .value((condition == "reparentedPath" ? [containers[2]] : [f.leave]) as CFArray)
        default: return .missing
        }
      }
      return base?(f, element, attribute)
    }
    let value =
      condition == "sourceRun"
      ? Reader.snapshot(for: .callWindow(.zoom), holderPID: fixture.pid, access: fixture.access)
      : Reader.callWindowSnapshot(family: .zoom, appPID: fixture.pid, access: fixture.access)
    #expect(value.continuity == .unknown)
    if condition == "detachedControl" {
      let old = Reader.boundedCopy(
        fixture.leave, kAXTitleAttribute as CFString,
        until: fixture.instant.advanced(by: .seconds(1)), access: fixture.access)
      guard case .value(let title) = old else {
        Issue.record("Old detached button must remain readable")
        return
      }
      #expect((title as? String) == "Meet")
    }
    #expect(fixture.refused.isEmpty)
  }

  @Test(
    "Zoom Home bounds and failed reads never authorize a terminal state",
    arguments: [
      "windowRead", "scopeRead", "childRead", "deadline", "urlType", "nodeLimit", "cycle",
    ])
  func zoomHomeReadBoundaries(condition: String) {
    let (fixture, containers) = zoomHomeFixture()
    let base = fixture.response
    fixture.response = { f, element, attribute in
      if condition == "windowRead", CFEqual(element, f.window), attribute == "AXMinimized" {
        return .failed
      }
      if CFEqual(element, f.page), attribute == "AXURL" {
        if condition == "scopeRead" { return .failed }
        if condition == "urlType" { return .value(NSNumber(value: 1)) }
        if condition == "deadline" { f.instant = f.instant.advanced(by: .seconds(1)) }
      }
      if condition == "childRead", CFEqual(element, f.page), attribute == "AXChildren" {
        return .failed
      }
      if condition == "nodeLimit", CFEqual(element, f.window), attribute == "AXChildren" {
        return .value(Array(repeating: containers[0], count: 801) as CFArray)
      }
      if condition == "cycle", CFEqual(element, containers[1]), attribute == "AXChildren" {
        return .value([containers[1]] as CFArray)
      }
      return base?(f, element, attribute)
    }
    #expect(
      Reader.callWindowSnapshot(family: .zoom, appPID: fixture.pid, access: fixture.access)
        .continuity == .unknown)
    #expect(fixture.refused.isEmpty)
    #expect(fixture.issued.allSatisfy { $0 > 0 && $0 <= 0.25 })
  }

  @Test(
    "A separate Meet button cannot cover unresolved sibling control metadata",
    arguments: [false, true])
  func zoomHomeUnresolvedSiblingButton(late: Bool) {
    let (fixture, _) = zoomHomeFixture()
    let base = fixture.response
    var rootReads = 0
    fixture.response = { f, element, attribute in
      if CFEqual(element, f.page), attribute == "AXChildren" {
        rootReads += 1
        return .value([f.leave, f.heading] as CFArray)
      }
      if CFEqual(element, f.heading) {
        switch attribute {
        case "AXRole": return .value("AXButton" as CFString)
        case "AXTitle", "AXDescription":
          return !late || rootReads > 1 ? .missing : .value("Other action" as CFString)
        default: return .missing
        }
      }
      return base?(f, element, attribute)
    }
    #expect(
      Reader.callWindowSnapshot(family: .zoom, appPID: fixture.pid, access: fixture.access)
        .continuity == .unknown)
  }

  @Test("Exact Back to meeting proof wins unresolved sibling button labels")
  func zoomHomeBackWinsMissingSibling() {
    let (fixture, _) = zoomHomeFixture()
    fixture.leaveTitle = "Back to meeting"
    fixture.leaveDescription = "Back to meeting"
    let base = fixture.response
    fixture.response = { f, element, attribute in
      if CFEqual(element, f.page), attribute == "AXChildren" {
        return .value([f.leave, f.heading] as CFArray)
      }
      if CFEqual(element, f.heading) {
        return attribute == "AXRole" ? .value("AXButton" as CFString) : .missing
      }
      return base?(f, element, attribute)
    }
    #expect(
      Reader.callWindowSnapshot(family: .zoom, appPID: fixture.pid, access: fixture.access)
        .continuity == .ongoing(family: .zoom, room: "pid-70000"))
  }

  @Test("Slow optional Meet controls leave time to return the already-qualified start and owner")
  func slowMeetContinuityPreservesStartReturnBudget() {
    let fixture = Fixture()
    fixture.leaveTitle = "Other action"
    fixture.leaveDescription = "Other action"
    let began = fixture.instant
    let overall = began.advanced(by: .seconds(1))
    var qualifiedURL = false
    var trace: [(attribute: String, allowance: Float, before: Duration, after: Duration)] = []
    fixture.response = { f, element, attribute in
      if !qualifiedURL, CFEqual(element, f.page), attribute == "AXURL" {
        qualifiedURL = true
        return nil
      }
      guard qualifiedURL else { return nil }
      let allowance = f.issued.last ?? 0
      let before = began.duration(to: f.instant)
      // A bounded native read may consume its installed allowance. Never advance
      // beyond that allowance, and do not sleep or model a real worker timer.
      f.instant = f.instant.advanced(by: .seconds(Double(allowance)))
      trace.append((attribute, allowance, before, began.duration(to: f.instant)))
      return nil
    }
    let result = Reader.snapshot(
      for: .browser(.chrome), holderPID: fixture.pid, access: fixture.access)
    #expect(result.startEvidence == .call(family: .googleMeet, room: "abc-defg-hij"))
    #expect(result.continuity == .unknown)
    #expect(
      fixture.instant.duration(to: overall) >= .milliseconds(100),
      "AX clock/allowance trace: \(trace)")
    #expect(result.owner?.pid == fixture.pid)
    #expect(!trace.isEmpty && trace.allSatisfy { $0.allowance > 0 && $0.allowance <= 0.25 })
    #expect(fixture.refused.isEmpty)
  }

  @Test("Late qualified URL discovery skips optional Meet controls and still returns start")
  func lateMeetURLSkipsOptionalState() {
    let fixture = Fixture()
    let began = fixture.instant
    var slowDiscoveryReads = 3
    var qualifiedURL = false
    var optionalReads = 0
    fixture.response = { f, element, attribute in
      if qualifiedURL {
        optionalReads += 1
        return nil
      }
      if CFEqual(element, f.page), attribute == "AXURL" {
        qualifiedURL = true
        return nil
      }
      if slowDiscoveryReads > 0 {
        slowDiscoveryReads -= 1
        f.instant = f.instant.advanced(by: .seconds(Double(f.issued.last ?? 0)))
      }
      return nil
    }
    let result = Reader.snapshot(
      for: .browser(.chrome), holderPID: fixture.pid, access: fixture.access)
    #expect(qualifiedURL && slowDiscoveryReads == 0)
    #expect(began.duration(to: fixture.instant) == .milliseconds(750))
    #expect(optionalReads == 0)
    #expect(result.startEvidence == .call(family: .googleMeet, room: "abc-defg-hij"))
    #expect(result.continuity == .unknown && result.owner?.pid == fixture.pid)
    #expect(fixture.refused.isEmpty)
  }

  @Test("A fast Meet cue retains a separate bounded allowance for same-room revalidation")
  func meetRoomRevalidationUsesReservedBudget() {
    let fixture = Fixture()
    fixture.leaveTitle = "Leave call"
    let began = fixture.instant
    var urlReads = 0
    var delayedRoot = false
    var revalidationAllowance: Float = 0
    fixture.response = { f, element, attribute in
      if CFEqual(element, f.page), attribute == "AXURL" {
        urlReads += 1
        if urlReads > 1 {
          revalidationAllowance = f.issued.last ?? 0
          f.instant = f.instant.advanced(by: .seconds(Double(revalidationAllowance)))
        }
      } else if urlReads == 1, !delayedRoot, CFEqual(element, f.page), attribute == "AXRole" {
        delayedRoot = true
        f.instant = f.instant.advanced(by: .seconds(Double(f.issued.last ?? 0) * 0.96))
      }
      return nil
    }
    let result = Reader.snapshot(
      for: .browser(.chrome), holderPID: fixture.pid, access: fixture.access)
    #expect(delayedRoot && urlReads == 2 && revalidationAllowance == 0.25)
    #expect(result.continuity == .ongoing(family: .googleMeet, room: "abc-defg-hij"))
    #expect(result.startEvidence == .call(family: .googleMeet, room: "abc-defg-hij"))
    #expect(result.owner?.pid == fixture.pid)
    #expect(began.duration(to: fixture.instant) < .milliseconds(900))
    #expect(fixture.refused.isEmpty)
  }

  @Test("An observed end heading before a slow unfinished sibling does not establish end")
  func slowMeetSiblingAfterEndHeadingIsUnknown() {
    let fixture = Fixture()
    fixture.meetHeading = "You left the meeting"
    fixture.leaveTitle = "Other action"
    var delayed = false
    fixture.response = { f, element, attribute in
      if CFEqual(element, f.leave), attribute == "AXRole" {
        delayed = true
        f.instant = f.instant.advanced(by: .seconds(Double(f.issued.last ?? 0)))
      }
      return nil
    }
    let result = Reader.snapshot(
      for: .browser(.chrome), holderPID: fixture.pid, access: fixture.access)
    #expect(delayed)
    #expect(result.continuity == .unknown)
    #expect(result.startEvidence == .call(family: .googleMeet, room: "abc-defg-hij"))
    #expect(result.owner?.pid == fixture.pid)
    #expect(fixture.refused.isEmpty)
  }

  @Test("Healthy browser descendant URL still proves the call")
  func healthyBrowserURL() {
    let fixture = Fixture()
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access).startEvidence
        == .call(family: .googleMeet, room: "abc-defg-hij"))
  }

  @Test(
    "A Brave Teams guest preview only offers Ask until the page shows the joined control",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4094"))
  func teamsGuestPreviewNeedsJoinedControl() {
    let fixture = Fixture()
    let room = "teams.live.com/light-meetings/launch?p=fixture-room"
    fixture.pageURL = "https://" + room
    fixture.ownerBundle = "com.brave.Browser"
    fixture.leaveTitle = "Join now"
    var control = "prejoin-join-button"
    fixture.response = { f, node, attribute in
      guard CFEqual(node, f.leave), attribute == "AXDOMIdentifier" else { return nil }
      return .value(control as CFString)
    }

    let preview = Reader.snapshot(
      for: .browser(.brave), holderPID: fixture.pid, access: fixture.access)
    #expect(preview.startEvidence == .microphoneOnly(family: .teams, room: room))

    control = "hangup-button"
    let joined = Reader.snapshot(
      for: .browser(.brave), holderPID: fixture.pid, access: fixture.access)
    #expect(joined.startEvidence == .call(family: .teams, room: room))
    #expect(joined.owner?.pid == fixture.pid)
  }

  @Test(
    "A readable focused Teams preview can offer Ask while another window is inconclusive",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4094"))
  func teamsPreviewCanAskDespiteInconclusiveSibling() {
    let fixture = Fixture()
    let unreadable = AXUIElementCreateApplication(71_121)
    fixture.ownerBundle = "com.brave.Browser"
    fixture.pageURL = "https://teams.live.com/light-meetings/launch?p=fixture-room"
    fixture.windows = [fixture.window, unreadable]
    fixture.response = { _, node, attribute in
      CFEqual(node, unreadable) && attribute == "AXRole" ? .failed : nil
    }

    let preview = Reader.snapshot(
      for: .browser(.brave), holderPID: fixture.pid, access: fixture.access)
    #expect(
      preview.startEvidence
        == .inconclusiveTeamsPreview(
          room: "teams.live.com/light-meetings/launch?p=fixture-room"))
  }

  @Test(
    "A Chrome Teams guest read loses start proof when the browser run changes",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4094"))
  func teamsGuestJoinedEvidenceRejectsReplacedOwner() {
    let fixture = Fixture()
    fixture.pageURL = "https://teams.live.com/light-meetings/launch?p=fixture-room"
    fixture.leaveTitle = "Leave"
    let access = fixture.access
    var changingAccess = access
    var runs = 0
    changingAccess.appRun = { pid in
      runs += 1
      if runs == 2 { fixture.ownerBirth += 1 }
      return access.appRun(pid)
    }
    fixture.response = { f, node, attribute in
      guard CFEqual(node, f.leave), attribute == "AXDOMIdentifier" else { return nil }
      return .value("hangup-button" as CFString)
    }

    let snapshot = Reader.snapshot(
      for: .browser(.chrome), holderPID: fixture.pid, access: changingAccess)
    #expect(snapshot.startEvidence == .unknown)
    #expect(snapshot.owner == nil)
  }

  @Test(
    "A single joined Teams guest room can be found behind a different Brave window",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4094"))
  func teamsGuestFindsOnlyJoinedSiblingWindow() {
    let fixture = Fixture()
    let blank = AXUIElementCreateApplication(71_101)
    let otherWindow = AXUIElementCreateApplication(71_102)
    let otherPage = AXUIElementCreateApplication(71_103)
    let otherLeave = AXUIElementCreateApplication(71_104)
    let room = "teams.live.com/light-meetings/launch?p=first"
    fixture.ownerBundle = "com.brave.Browser"
    fixture.pageURL = "https://" + room
    fixture.leaveTitle = "Leave"
    fixture.windows = [blank, fixture.window]
    var focusedCall = false
    fixture.response = { f, node, attribute in
      if attribute == "AXFocusedWindow" { return .value(focusedCall ? f.window : blank) }
      if attribute == "AXDOMIdentifier",
        CFEqual(node, f.leave) || CFEqual(node, otherLeave)
      {
        return .value("hangup-button" as CFString)
      }
      if CFEqual(node, otherWindow), attribute == "AXChildren" {
        return .value([otherPage] as CFArray)
      }
      if CFEqual(node, otherPage) {
        switch attribute {
        case "AXRole": return .value("AXWebArea" as CFString)
        case "AXURL":
          return .value("https://teams.live.com/light-meetings/launch?p=other" as CFString)
        case "AXChildren": return .value([otherLeave] as CFArray)
        default: return nil
        }
      }
      if CFEqual(node, otherLeave), attribute == "AXRole" { return .value("AXButton" as CFString) }
      return nil
    }

    let single = Reader.snapshot(
      for: .browser(.brave), holderPID: fixture.pid, access: fixture.access)
    #expect(single.startEvidence == .call(family: .teams, room: room))
    #expect(single.owner?.pid == fixture.pid)

    fixture.windows.append(otherWindow)
    let ambiguous = Reader.snapshot(
      for: .browser(.brave), holderPID: fixture.pid, access: fixture.access)
    #expect(ambiguous.startEvidence == .unknown)

    focusedCall = true
    let focusedButAmbiguous = Reader.snapshot(
      for: .browser(.brave), holderPID: fixture.pid, access: fixture.access)
    #expect(focusedButAmbiguous.startEvidence == .unknown)
  }

  @Test(
    "Teams guest proof follows the selected tab when an old page still reads as joined",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4094"), arguments: [false, true])
  func teamsGuestRecoveryRechecksSelectedDocument(focused: Bool) {
    let fixture = Fixture()
    let blank = AXUIElementCreateApplication(71_111)
    let laterPage = AXUIElementCreateApplication(71_112)
    fixture.ownerBundle = "com.brave.Browser"
    fixture.pageURL = "https://teams.live.com/light-meetings/launch?p=first"
    fixture.leaveTitle = "Leave"
    fixture.windows = [blank, fixture.window]
    var windowsReads = 0
    var readLeaveControl = false
    fixture.response = { f, node, attribute in
      if attribute == "AXFocusedWindow" { return .value(focused ? f.window : blank) }
      if attribute == "AXWindows" { windowsReads += 1 }
      if windowsReads > 1 || (focused && readLeaveControl),
        CFEqual(node, f.window), attribute == "AXChildren"
      {
        return .value([laterPage] as CFArray)
      }
      if CFEqual(node, laterPage) {
        switch attribute {
        case "AXRole": return .value("AXWebArea" as CFString)
        case "AXURL": return .value("https://example.test/" as CFString)
        default: return .missing
        }
      }
      if CFEqual(node, f.leave), attribute == "AXDOMIdentifier" {
        readLeaveControl = true
        return .value("hangup-button" as CFString)
      }
      return nil
    }

    let snapshot = Reader.snapshot(
      for: .browser(.brave), holderPID: fixture.pid, access: fixture.access)
    #expect(readLeaveControl, "the old page exposed a joined control before the tab change")
    #expect(snapshot.startEvidence == .unknown)
  }

  @Test(
    "A proved Meet post-call page is not eligible to start another recording",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4142"))
  func endedMeetPageIsNotStartEvidence() {
    let fixture = Fixture()
    let heading = AXUIElementCreateApplication(70_003)
    fixture.response = { f, element, attribute in
      if CFEqual(element, f.page), attribute == "AXChildren" {
        return .value([heading] as CFArray)
      }
      guard CFEqual(element, heading) else { return nil }
      switch attribute {
      case "AXRole": return .value("AXHeading" as CFString)
      case "AXTitle": return .value("You left the meeting" as CFString)
      case "AXValue": return .value(NSNumber(value: 1))
      case "AXChildren": return .missing
      default: return .missing
      }
    }

    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access).startEvidence == .none
    )
  }

  @Test("A meeting URL alone never becomes independent ongoing-call proof")
  func urlOnlySnapshotIsUncertain() {
    let fixture = Fixture()
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access)
        == .init(startEvidence: .call(family: .googleMeet, room: "abc-defg-hij")))
  }

  @Test("Browser helper snapshots name the scanned regular owner run, not the microphone holder")
  func browserOwnerAttribution() {
    let fixture = Fixture()
    fixture.leaveTitle = "Leave call"
    fixture.ownerPID = 72_000
    let owner = AXUIElementCreateApplication(72_000)
    var ownerSelections = 0
    var scannedOwners: [AXUIElement] = []
    fixture.response = { _, node, attribute in
      if attribute == "AXFocusedWindow" { scannedOwners.append(node) }
      return nil
    }
    var access = fixture.access
    let select = access.appOwner
    access.appOwner = { rule, holder in
      #expect(rule == .browser(.chrome))
      #expect(holder == fixture.pid)
      ownerSelections += 1
      return select(rule, holder)
    }
    let value = Reader.snapshot(for: .browser(.chrome), holderPID: fixture.pid, access: access)
    #expect(
      value.owner
        == Reader.AppRun(
          pid: 72_000, bundleIdentifier: "com.google.Chrome",
          birthSeconds: 100, birthMicroseconds: 1))
    #expect(value.continuity == .ongoing(family: .googleMeet, room: "abc-defg-hij"))
    #expect(value.startEvidence == .call(family: .googleMeet, room: "abc-defg-hij"))
    #expect(ownerSelections == 1)
    #expect(scannedOwners.count == 1 && scannedOwners.allSatisfy { CFEqual($0, owner) })
    #expect(
      Reader.meetingPageSnapshot(appPID: 72_000, access: access).startEvidence
        == value.startEvidence)
    #expect(scannedOwners.count == 2, "each real entry uses one protected scan")
  }

  @Test("A native Teams helper keeps its room key while the exact regular owner is attributed")
  func teamsOwnerAttribution() {
    let fixture = teamsFixture()
    fixture.ownerBundle = "com.microsoft.teams2"
    var access = fixture.access
    access.regularTeamsPIDs = { [72_000] }
    access.appOwner = { _, _ in
      Issue.record("Teams must use its existing exact owner selection")
      return nil
    }
    let owner = AXUIElementCreateApplication(72_000)
    let response = fixture.response
    var scannedOwners: [AXUIElement] = []
    fixture.response = { f, node, attribute in
      if attribute == "AXWindows" { scannedOwners.append(node) }
      return response?(f, node, attribute)
    }
    let value = Reader.snapshot(for: .callApp(.teams), holderPID: fixture.pid, access: access)
    #expect(
      value.owner
        == Reader.AppRun(
          pid: 72_000, bundleIdentifier: "com.microsoft.teams2",
          birthSeconds: 100, birthMicroseconds: 1))
    #expect(value.startEvidence == .call(family: .teams, room: "pid-70000"))
    #expect(value.continuity == .ongoing(family: .teams, room: "pid-70000"))
    #expect(scannedOwners.count == 1 && scannedOwners.allSatisfy { CFEqual($0, owner) })
  }

  @Test("Healthy Zoom ownership preserves its exact window continuity")
  func zoomOwnerAttribution() {
    let fixture = Fixture()
    fixture.ownerBundle = "us.zoom.xos"
    let value = Reader.snapshot(
      for: .callWindow(.zoom), holderPID: fixture.pid, access: fixture.access)
    #expect(value.owner?.pid == fixture.pid)
    #expect(value.owner?.bundleIdentifier == "us.zoom.xos")
    #expect(value.continuity == .ongoing(family: .zoom, room: "pid-70000"))
    #expect(
      value.startEvidence
        == Reader.callWindowSnapshot(family: .zoom, appPID: fixture.pid, access: fixture.access)
        .startEvidence)
  }

  @Test(
    "Unverified owner metadata cannot authorize ended continuity",
    arguments: ["wrongBundle", "missingRun", "ambiguous", "differentPID", "missingBirth"])
  func unverifiedOwnerWithholdsContinuity(_ reason: String) {
    let fixture = Fixture()
    fixture.meetHeading = "You left the meeting"
    fixture.ownerUnambiguous = reason != "ambiguous"
    if reason == "wrongBundle" { fixture.ownerBundle = "com.example.unrelated" }
    if reason == "missingBirth" { fixture.ownerBirth = 0 }
    var access = fixture.access
    let getRun = access.appRun
    access.appRun = { pid in
      if reason == "missingRun" { return nil }
      if reason == "differentPID" {
        return .init(
          pid: 99_000, bundleIdentifier: "com.google.Chrome", birthSeconds: 100,
          birthMicroseconds: 1)
      }
      return getRun(pid)
    }
    let value = Reader.snapshot(for: .browser(.chrome), holderPID: fixture.pid, access: access)
    #expect(value.owner == nil)
    #expect(value.continuity == .unknown)
    #expect(value.startEvidence == .none, "legacy non-call admission is not stronger call proof")
  }

  @Test(
    "Same-PID birth changes and disappearing owners cannot borrow a replacement",
    arguments: [true, false])
  func ownerChangesDuringScan(birthChanges: Bool) {
    let fixture = Fixture()
    fixture.leaveTitle = "Leave call"
    fixture.ownerPID = 72_000
    var selections = 0
    var runRequests: [Int32] = []
    var access = fixture.access
    access.appOwner = { _, _ in
      selections += 1
      return fixture.ownerPID.map { (pid: $0, unambiguous: true) }
    }
    access.appRun = { pid in
      runRequests.append(pid)
      if !birthChanges && runRequests.count > 1 { return nil }
      return .init(
        pid: pid, bundleIdentifier: "com.google.Chrome",
        birthSeconds: birthChanges && runRequests.count > 1 ? 101 : 100, birthMicroseconds: 1)
    }
    fixture.response = { f, _, attribute in
      if attribute == "AXFocusedWindow" { f.ownerPID = 73_000 }
      return nil
    }
    let value = Reader.snapshot(for: .browser(.chrome), holderPID: fixture.pid, access: access)
    #expect(value.owner == nil)
    #expect(value.continuity == .unknown)
    #expect(value.startEvidence == .call(family: .googleMeet, room: "abc-defg-hij"))
    #expect(selections == 1)
    #expect(runRequests == [72_000, 72_000])
  }

  @Test(
    "Unresolved owners and exhausted metadata budgets do not start a new protected scan",
    arguments: [true, false])
  func unavailableOwnerBeforeScan(exhausted: Bool) {
    let fixture = Fixture()
    var access = fixture.access
    access.appOwner = { _, _ in
      if exhausted {
        fixture.instant = fixture.instant.advanced(by: .seconds(2))
        return (pid: fixture.pid, unambiguous: true)
      }
      return nil
    }
    let value = Reader.snapshot(for: .browser(.chrome), holderPID: fixture.pid, access: access)
    #expect(value == .init(startEvidence: .unknown))
    #expect(fixture.messages.isEmpty)
  }

  @Test("An unresolved legacy microphone-only native owner keeps its existing start meaning")
  func unownedLegacyNativeAdmission() {
    let fixture = Fixture()
    var access = fixture.access
    access.appOwner = { _, _ in nil }
    let value = Reader.snapshot(for: .callApp(.facetime), holderPID: fixture.pid, access: access)
    #expect(value == .init(startEvidence: .call(family: .facetime, room: "pid-70000")))
    #expect(fixture.messages.isEmpty)
  }

  func retainedBrowserTarget() -> Reader.RetainedTarget {
    .init(
      rule: .browser(.chrome), holderPID: 70_000,
      owner: .init(
        pid: 72_000, bundleIdentifier: "com.google.Chrome", birthSeconds: 100,
        birthMicroseconds: 1), family: .googleMeet, room: "abc-defg-hij")
  }

  @Test("Retained browser reads scan the captured regular owner with no new start admission")
  func retainedBrowserUsesExactOwner() {
    let fixture = Fixture()
    fixture.leaveTitle = "Leave call"
    let target = retainedBrowserTarget()
    let owner = AXUIElementCreateApplication(target.owner.pid)
    var scanned: [AXUIElement] = []
    fixture.response = { _, node, attribute in
      if attribute == "AXFocusedWindow" { scanned.append(node) }
      return nil
    }
    var access = fixture.access
    access.appOwner = { _, _ in
      Issue.record("Retained queries must not resolve another owner")
      return nil
    }
    let value = Reader.snapshot(for: target, access: access)
    #expect(value.startEvidence == .unknown)
    #expect(value.owner == target.owner)
    #expect(value.continuity == .ongoing(family: .googleMeet, room: "abc-defg-hij"))
    #expect(scanned.count == 1 && scanned.allSatisfy { CFEqual($0, owner) })
    #expect(fixture.refused.isEmpty)
  }

  @Test(
    "Retained Teams keeps the original holder room without re-resolving an owner",
    arguments: [true, false])
  func retainedTeamsKeepsRoom(home: Bool) {
    let fixture = teamsFixture(home: home)
    fixture.ownerBundle = "com.microsoft.teams2"
    let target = Reader.RetainedTarget(
      rule: .callApp(.teams), holderPID: fixture.pid,
      owner: .init(
        pid: 72_000, bundleIdentifier: fixture.ownerBundle, birthSeconds: 100,
        birthMicroseconds: 1), family: .teams, room: "pid-70000")
    var access = fixture.access
    access.regularTeamsPIDs = {
      Issue.record("Captured owner requires no Teams owner selection")
      return []
    }
    access.appOwner = { _, _ in
      Issue.record("Captured owner must not be replaced")
      return nil
    }
    let value = Reader.snapshot(for: target, access: access)
    #expect(value.startEvidence == .unknown)
    #expect(value.owner == target.owner)
    #expect(
      value.continuity
        == (home
          ? .ended(family: .teams, room: "pid-70000") : .ongoing(family: .teams, room: "pid-70000"))
    )
  }

  @Test(
    "Retained preflight rejects unavailable or replaced identity before SDK work",
    arguments: ["bundle", "birth", "missing", "trust", "deadline"])
  func retainedPreflightRejectsInvalidRun(_ reason: String) {
    let fixture = Fixture()
    fixture.leaveTitle = "Leave call"
    let target = retainedBrowserTarget()
    var access = fixture.access
    access.appOwner = { _, _ in
      Issue.record("No replacement resolution is allowed")
      return nil
    }
    access.isTrusted = { reason != "trust" }
    access.appRun = { pid in
      if reason == "missing" { return nil }
      if reason == "deadline" { fixture.instant = fixture.instant.advanced(by: .seconds(2)) }
      return .init(
        pid: pid, bundleIdentifier: reason == "bundle" ? "com.example.other" : "com.google.Chrome",
        birthSeconds: reason == "birth" ? 101 : 100, birthMicroseconds: 1)
    }
    #expect(Reader.snapshot(for: target, access: access) == .init(startEvidence: .unknown))
    #expect(fixture.messages.isEmpty, "invalid preflight must not wake or message the captured PID")
  }

  @Test("Retained postflight withholds a run changed during the protected read")
  func retainedPostflightRejectsChangedRun() {
    let fixture = Fixture()
    fixture.leaveTitle = "Leave call"
    let target = retainedBrowserTarget()
    var requests: [Int32] = []
    var access = fixture.access
    access.appOwner = { _, _ in
      Issue.record("No convenient replacement owner")
      return nil
    }
    access.appRun = { pid in
      requests.append(pid)
      return .init(
        pid: pid, bundleIdentifier: "com.google.Chrome",
        birthSeconds: requests.count == 1 ? 100 : 101, birthMicroseconds: 1)
    }
    #expect(Reader.snapshot(for: target, access: access) == .init(startEvidence: .unknown))
    #expect(requests == [72_000, 72_000])
    #expect(
      fixture.messages.contains("AXFocusedWindow"), "the postflight control must actually scan")
  }

  @Test(
    "Another browser room cannot supply retained ongoing or ended proof", arguments: [true, false])
  func retainedBrowserDoesNotBorrowRoom(ended: Bool) {
    let fixture = Fixture()
    fixture.pageURL = "https://meet.google.com/xyz-wxyz-xyz"
    if ended {
      fixture.meetHeading = "You left the meeting"
    } else {
      fixture.leaveTitle = "Leave call"
    }
    let target = retainedBrowserTarget()
    let value = Reader.snapshot(for: target, access: fixture.access)
    #expect(value.startEvidence == .unknown)
    #expect(value.owner == target.owner)
    #expect(value.continuity == .unknown)
  }

  @Test("Meet leave-heading scan reports page-end evidence and suppresses start admission")
  func normalMeetLeaveSnapshot() {
    let fixture = Fixture()
    fixture.meetHeading = "You left the meeting"
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access)
        == .init(
          startEvidence: .none, continuity: .ended(family: .googleMeet, room: "abc-defg-hij")))
    #expect(fixture.refused.isEmpty, "every exact handle must receive its own timeout")
  }

  @Test("Meet host End-for-everyone has the separate verified ended heading")
  func hostMeetEndSnapshot() {
    let fixture = Fixture()
    fixture.meetHeading = "You've ended the meeting for everyone"
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access)
        == .init(
          startEvidence: .none, continuity: .ended(family: .googleMeet, room: "abc-defg-hij")))
  }

  @Test(
    "A same-page Leave control wins even when an end-like heading was encountered first",
    arguments: [true, false])
  func ongoingMeetWins(title: Bool) {
    let fixture = Fixture()
    fixture.meetHeading = "You left the meeting"
    fixture.leaveTitle = title ? "Leave call" : ""
    fixture.leaveDescription = title ? nil : "Leave call"
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access)
        == .init(
          startEvidence: .call(family: .googleMeet, room: "abc-defg-hij"),
          continuity: .ongoing(family: .googleMeet, room: "abc-defg-hij")))
  }

  @Test(
    "Near-match, confirmation and unsupported headings are not ended proof",
    arguments: [
      "You left the meeting early", "End the call or just leave?", "Unrecognized localized UI",
    ])
  func unrecognizedMeetHeading(_ text: String) {
    let fixture = Fixture()
    fixture.meetHeading = text
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access).continuity == .unknown
    )
  }

  @Test("Malformed, missing and non-level-one end metadata remains unknown")
  func invalidMeetHeadingMetadata() {
    let levels: [Reader.CopyResult] = [
      .missing, .failed, .value("1" as CFString), .value(NSNumber(value: true)),
      .value(NSNumber(value: 2)),
    ]
    for level in levels {
      let fixture = Fixture()
      fixture.meetHeading = "You left the meeting"
      fixture.meetHeadingLevel = level
      #expect(
        Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access).continuity
          == .unknown)
    }
    let malformed = Fixture()
    malformed.meetHeading = "You left the meeting"
    malformed.response = { f, node, attribute in
      CFEqual(node, f.heading) && attribute == "AXTitle" ? .value(NSNumber(value: 1)) : nil
    }
    #expect(
      Reader.meetingPageSnapshot(appPID: malformed.pid, access: malformed.access).continuity
        == .unknown)
  }

  @Test("A heading elsewhere in the browser window cannot end the matched page")
  func meetEndCueOutsidePage() {
    let fixture = Fixture()
    fixture.meetHeading = "You left the meeting"
    fixture.response = { f, node, attribute in
      guard attribute == "AXChildren" else { return nil }
      if CFEqual(node, f.window) { return .value([f.page, f.heading] as CFArray) }
      return CFEqual(node, f.page) ? .missing : nil
    }
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access).continuity == .unknown
    )
  }

  @Test("A nested embedded document cannot lend its heading to the Meet page")
  func meetEndCueInNestedDocument() {
    let fixture = Fixture()
    fixture.meetHeading = "You left the meeting"
    let nested = AXUIElementCreateApplication(80_003)
    fixture.response = { f, node, attribute in
      if CFEqual(node, f.page), attribute == "AXChildren" { return .value([nested] as CFArray) }
      guard CFEqual(node, nested) else { return nil }
      switch attribute {
      case "AXRole": return .value("AXWebArea" as CFString)
      case "AXChildren": return .value([f.heading] as CFArray)
      default: return .missing
      }
    }
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access).continuity == .unknown
    )
    #expect(!fixture.messages.contains("AXTitle"), "embedded document labels must not be read")
  }

  @Test(
    "Nested or ancestry-unverified URL roots retain legacy admission without continuity",
    arguments: ["embedded", "failed", "missing", "malformed"])
  func nestedURLCannotBecomeContinuityRoot(_ ancestor: String) {
    let fixture = Fixture()
    fixture.meetHeading = "You left the meeting"
    let nested = AXUIElementCreateApplication(80_003)
    fixture.response = { f, node, attribute in
      if CFEqual(node, f.page) {
        switch attribute {
        case "AXRole":
          switch ancestor {
          case "failed": return .failed
          case "missing": return .missing
          case "malformed": return .value(NSNumber(value: 1))
          default: return .value("AXWebArea" as CFString)
          }
        case "AXURL": return .missing
        case "AXChildren": return .value([nested] as CFArray)
        default: return nil
        }
      }
      guard CFEqual(node, nested) else { return nil }
      switch attribute {
      case "AXRole": return .value("AXWebArea" as CFString)
      case "AXURL": return .value("https://meet.google.com/abc-defg-hij" as CFString)
      case "AXChildren": return .value([f.heading] as CFArray)
      default: return .missing
      }
    }
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access)
        == .init(startEvidence: .call(family: .googleMeet, room: "abc-defg-hij")))
    #expect(!fixture.messages.contains("AXTitle"), "untrusted descendants cannot supply state cues")
  }

  @Test("A document fallback remains start evidence but cannot authorize an end scan")
  func meetDocumentHasNoContinuityScope() {
    let fixture = Fixture()
    fixture.pageURL = nil
    fixture.document = "https://meet.google.com/abc-defg-hij"
    fixture.meetHeading = "You left the meeting"
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access)
        == .init(startEvidence: .call(family: .googleMeet, room: "abc-defg-hij")))
  }

  @Test("A changed room invalidates ended proof before return")
  func meetRoomRevalidation() {
    let fixture = Fixture()
    fixture.meetHeading = "You left the meeting"
    var reads = 0
    fixture.response = { f, node, attribute in
      guard CFEqual(node, f.page), attribute == "AXURL" else { return nil }
      reads += 1
      let url =
        reads == 1 ? "https://meet.google.com/abc-defg-hij" : "https://meet.google.com/xyz-wxyz-xyz"
      return .value(url as CFString)
    }
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access)
        == .init(startEvidence: .unknown))
  }

  @Test("A page whose role changes after URL lookup cannot supply ended proof")
  func meetRootRoleChanges() {
    let fixture = Fixture()
    fixture.meetHeading = "You left the meeting"
    var roleReads = 0
    fixture.response = { f, node, attribute in
      guard CFEqual(node, f.page), attribute == "AXRole" else { return nil }
      roleReads += 1
      return .value((roleReads == 1 ? "AXWebArea" : "AXGroup") as CFString)
    }
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access)
        == .init(startEvidence: .unknown))
  }

  @Test("Native NSURL addresses work for the observed ended-page route")
  func meetNSURLSnapshot() throws {
    let fixture = Fixture()
    fixture.meetHeading = "You left the meeting"
    let address = try #require(URL(string: "https://meet.google.com/meet/abc-defg-hij")) as NSURL
    fixture.response = { f, node, attribute in
      CFEqual(node, f.page) && attribute == "AXURL" ? .value(address) : nil
    }
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access).continuity
        == .ended(family: .googleMeet, room: "abc-defg-hij"))
  }

  @Test("Partial or exhausted state scans do not claim an ended call", arguments: [true, false])
  func incompleteMeetStateScan(partial: Bool) {
    let fixture = Fixture()
    fixture.meetHeading = "You left the meeting"
    let unreadable = AXUIElementCreateApplication(80_003)
    fixture.response = { f, node, attribute in
      if partial {
        if CFEqual(node, f.page), attribute == "AXChildren" {
          return .value([f.heading, unreadable] as CFArray)
        }
        if CFEqual(node, unreadable), attribute == "AXRole" { return .failed }
      } else if CFEqual(node, f.heading), attribute == "AXValue" {
        f.instant = f.instant.advanced(by: .seconds(1))
      }
      return nil
    }
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access).continuity == .unknown
    )
  }

  @Test(
    "Unsearched depth or node-limit descendants cannot prove a Meet call ended",
    arguments: [true, false])
  func boundedMeetStateScan(depth: Bool) {
    let fixture = Fixture()
    fixture.meetHeading = "You left the meeting"
    let nodes = (0..<(depth ? 34 : 800)).map { AXUIElementCreateApplication(Int32(81_000 + $0)) }
    fixture.response = { f, node, attribute in
      if CFEqual(node, f.page), attribute == "AXChildren" {
        return .value(([f.heading] + (depth ? [nodes[0]] : nodes)) as CFArray)
      }
      guard let index = nodes.firstIndex(where: { CFEqual($0, node) }) else { return nil }
      if attribute == "AXRole" { return .value("AXGroup" as CFString) }
      if attribute == "AXChildren", depth, index + 1 < nodes.count {
        return .value([nodes[index + 1]] as CFArray)
      }
      return .missing
    }
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access).continuity == .unknown
    )
  }

  @Test("Other browser vendors keep start admission without borrowing Meet's end language")
  func otherBrowserVendorHasUnknownContinuity() {
    let fixture = Fixture()
    fixture.pageURL = "https://zoom.us/j/123456789"
    fixture.meetHeading = "You left the meeting"
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access)
        == .init(startEvidence: .call(family: .zoom, room: "123456789")))
    #expect(!fixture.messages.contains("AXTitle"))
  }

  @Test(
    "#4135 a signed-in Meet address /meet/<code> proves the call, from the page or the document")
  func meetPrefixedAddress() {
    let page = Fixture()
    page.pageURL = "https://meet.google.com/meet/abc-defg-hij"
    #expect(
      Reader.meetingPageSnapshot(appPID: page.pid, access: page.access).startEvidence
        == .call(family: .googleMeet, room: "abc-defg-hij"))
    let document = Fixture()
    document.pageURL = nil
    document.document = "https://meet.google.com/meet/abc-defg-hij"
    document.response = { _, _, attribute in attribute == "AXChildren" ? .failed : nil }
    #expect(
      Reader.meetingPageSnapshot(appPID: document.pid, access: document.access).startEvidence
        == .call(family: .googleMeet, room: "abc-defg-hij"))
  }

  @Test(
    "Each Zoom window gets its own timeout",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4127"))
  func zoomWindowTimeout() {
    let fixture = Fixture()
    fixture.requireExactTimeout = true
    let result = Reader.callWindowSnapshot(
      family: .zoom, appPID: fixture.pid, access: fixture.access
    ).startEvidence
    #expect(
      result == .call(family: .zoom, room: "pid-70000"),
      "Transport refused unconfigured window attributes: \(fixture.refused)")
  }

  @Test("A Zoom window uses the remaining whole-scan allowance")
  func shrinkingScanBudget() {
    let fixture = Fixture()
    fixture.response = { rig, _, attribute in
      if attribute == "AXWindows" { rig.instant = rig.instant.advanced(by: .milliseconds(900)) }
      return nil
    }
    #expect(
      Reader.callWindowSnapshot(family: .zoom, appPID: fixture.pid, access: fixture.access)
        .startEvidence
        == .call(family: .zoom, room: "pid-70000"))
    #expect(fixture.issued == [0.25, 0.1])
  }

  @Test("Refused timeout setup never sends an AX message")
  func refusedSetupSendsNothing() {
    let fixture = Fixture()
    fixture.refuseSetup = true
    let result = Reader.boundedCopy(
      fixture.window, kAXTitleAttribute as CFString,
      until: fixture.instant.advanced(by: .seconds(1)), access: fixture.access)
    guard case .unavailable = result else {
      Issue.record("Refused setup must be unavailable")
      return
    }
    #expect(fixture.issued.count == 1)
    #expect(fixture.messages.isEmpty)
  }

  @Test("An already expired budget performs no setup or read")
  func expiredBudgetSendsNothing() {
    let fixture = Fixture()
    let result = Reader.boundedCopy(
      fixture.window, kAXTitleAttribute as CFString, until: fixture.instant, access: fixture.access)
    guard case .unavailable = result else {
      Issue.record("Expired budget must be unavailable")
      return
    }
    #expect(fixture.issued.isEmpty)
    #expect(fixture.messages.isEmpty)
  }

  @Test("A late successful window reply stays unknown and stops further IPC")
  func lateWindowReply() {
    let fixture = Fixture()
    fixture.response = { rig, _, attribute in
      if attribute == "AXIdentifier" { rig.instant = rig.instant.advanced(by: .seconds(1)) }
      return nil
    }
    #expect(
      Reader.callWindowSnapshot(family: .zoom, appPID: fixture.pid, access: fixture.access)
        .startEvidence == .unknown)
    #expect(fixture.messages == ["AXWindows", "AXIdentifier"])
  }

  @Test("A later positive Zoom window survives earlier uncertainty")
  func positiveAfterUncertainWindow() {
    let fixture = Fixture()
    let uncertain = AXUIElementCreateApplication(70_003)
    fixture.windows = [uncertain, fixture.window]
    fixture.response = { _, node, attribute in
      guard CFEqual(node, uncertain) else { return nil }
      return attribute == "AXIdentifier" ? .failed : .missing
    }
    #expect(
      Reader.callWindowSnapshot(family: .zoom, appPID: fixture.pid, access: fixture.access)
        .startEvidence
        == .call(family: .zoom, room: "pid-70000"))
  }

  @Test("A browser wake that spends the budget prevents focused-window IPC")
  func exhaustedBrowserWake() {
    let fixture = Fixture()
    fixture.response = { rig, _, attribute in
      if attribute == "AXRole" { rig.instant = rig.instant.advanced(by: .seconds(1)) }
      return nil
    }
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access).startEvidence
        == .unknown)
    #expect(fixture.messages == ["AXRole"])
  }

  @Test("A browser wake with refused setup sends no message")
  func refusedBrowserWake() {
    let fixture = Fixture()
    fixture.refuseSetup = true
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access).startEvidence
        == .unknown)
    #expect(fixture.messages.isEmpty)
  }

  @Test("A quick role-read error preserves later browser call evidence")
  func quickBrowserRoleError() {
    let fixture = Fixture()
    var roleErrorObserved = false
    fixture.response = { rig, node, attribute in
      if attribute == "AXRole", CFEqual(node, rig.window) == false,
        CFEqual(node, rig.page) == false
      {
        roleErrorObserved = true
        return .failed
      }
      return nil
    }
    #expect(
      Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access).startEvidence
        == .call(family: .googleMeet, room: "abc-defg-hij"))
    #expect(roleErrorObserved)
  }

  @Test(
    "An incomplete walk still accepts an authoritative document address",
    arguments: ["https://meet.google.com/abc-defg-hij", "https://example.com/"])
  func documentAfterIncompleteWalk(address: String) {
    let fixture = Fixture()
    fixture.document = address
    fixture.response = { _, _, attribute in attribute == "AXChildren" ? .failed : nil }
    let result = Reader.meetingPageSnapshot(appPID: fixture.pid, access: fixture.access)
      .startEvidence
    if address == "https://meet.google.com/abc-defg-hij" {
      #expect(result == .call(family: .googleMeet, room: "abc-defg-hij"))
    } else {
      #expect(result == .none)
    }
  }

  @Test("Completed negative scans remain none, not unknown")
  func healthyNegativeScans() {
    let zoom = Fixture()
    zoom.identifier = nil
    #expect(
      Reader.callWindowSnapshot(family: .zoom, appPID: zoom.pid, access: zoom.access).startEvidence
        == .none)
    let browser = Fixture()
    browser.pageURL = nil
    #expect(
      Reader.meetingPageSnapshot(appPID: browser.pid, access: browser.access).startEvidence == .none
    )
  }

  func slackFixture(
    control: Reader.CopyResult, role: String = "AXButton", title: String? = nil
  ) -> Fixture {
    let fixture = Fixture()
    fixture.title = title
    fixture.response = { rig, node, attribute in
      if attribute == "AXRole", CFEqual(node, rig.page) { return .value(role as CFString) }
      if attribute == "AXDOMClassList" { return control }
      return nil
    }
    return fixture
  }

  @Test(
    "Exact Zoom and Slack window scans report ongoing continuity",
    arguments: [CallAppFamily.zoom, .slack])
  func exactCallWindowSnapshot(_ family: CallAppFamily) {
    let fixture =
      family == .zoom
      ? Fixture()
      : slackFixture(control: .value([SlackHuddleWindow.leaveClass] as CFArray))
    let snapshot = Reader.callWindowSnapshot(
      family: family, appPID: fixture.pid, access: fixture.access)
    #expect(
      snapshot
        == .init(
          startEvidence: .call(family: family, room: "pid-70000"),
          continuity: .ongoing(family: family, room: "pid-70000")))
    #expect(fixture.messages.filter { $0 == "AXWindows" }.count == 1)
    #expect(fixture.refused.isEmpty)
    #expect(
      Reader.callWindowSnapshot(family: family, appPID: fixture.pid, access: fixture.access)
        .startEvidence
        == snapshot.startEvidence)
    #expect(
      fixture.messages.filter { $0 == "AXWindows" }.count == 2,
      "each legacy or snapshot entry performs one scan")
  }

  @Test(
    "Title-only native admission does not become independent ongoing proof",
    arguments: [CallAppFamily.zoom, .slack])
  func callWindowTitleIsOnlyAdmission(_ family: CallAppFamily) {
    let fixture = family == .zoom ? Fixture() : slackFixture(control: .missing)
    fixture.identifier = nil
    fixture.title = family == .zoom ? "Réunion Zoom" : "Huddle"
    #expect(
      Reader.callWindowSnapshot(family: family, appPID: fixture.pid, access: fixture.access)
        == .init(startEvidence: .call(family: family, room: "pid-70000")))
  }

  @Test(
    "Later exact native proof wins earlier failed windows",
    arguments: [CallAppFamily.zoom, .slack])
  func callWindowExactAfterEarlierState(_ family: CallAppFamily) {
    let fixture =
      family == .zoom
      ? Fixture()
      : slackFixture(control: .value([SlackHuddleWindow.leaveClass] as CFArray))
    let earlier = AXUIElementCreateApplication(88_001)
    fixture.windows = [earlier, fixture.window]
    let response = fixture.response
    fixture.response = { f, node, attribute in
      if CFEqual(node, earlier) {
        return .failed
      }
      return response?(f, node, attribute)
    }
    #expect(
      Reader.callWindowSnapshot(family: family, appPID: fixture.pid, access: fixture.access)
        == .init(
          startEvidence: .call(family: family, room: "pid-70000"),
          continuity: .ongoing(family: family, room: "pid-70000")))
  }

  @Test(
    "Legacy title admission returns before optional later-window continuity work",
    arguments: [CallAppFamily.zoom, .slack])
  func legacyTitleDoesNotWaitForContinuity(_ family: CallAppFamily) {
    let fixture = family == .zoom ? Fixture() : slackFixture(control: .missing)
    fixture.identifier = nil
    fixture.title = family == .zoom ? "Zoom Meeting" : "Huddle"
    let later = AXUIElementCreateApplication(88_002)
    fixture.windows.append(later)
    let response = fixture.response
    var touchedLaterWindow = false
    fixture.response = { f, node, attribute in
      if CFEqual(node, later) {
        touchedLaterWindow = true
        f.instant = f.instant.advanced(by: .seconds(2))
        return .failed
      }
      return response?(f, node, attribute)
    }
    #expect(
      Reader.callWindowSnapshot(family: family, appPID: fixture.pid, access: fixture.access)
        .startEvidence
        == .call(family: family, room: "pid-70000"))
    #expect(
      !touchedLaterWindow, "the outer worker must receive admitted start evidence immediately")
    #expect(
      Reader.callWindowSnapshot(family: family, appPID: fixture.pid, access: fixture.access)
        == .init(startEvidence: .call(family: family, room: "pid-70000")))
    #expect(!touchedLaterWindow, "snapshot admission also avoids optional blocking lookahead")
  }

  @Test(
    "Legacy negative and failed native scans never become ended proof",
    arguments: [
      "zoomNegative", "slackNegative", "zoomDeadline", "slackWake", "zoomTimeout",
      "slackPartial", "slackMalformed", "zoomMalformed",
    ])
  func callWindowUnknownContinuity(_ condition: String) {
    let family: CallAppFamily = condition.hasPrefix("zoom") ? .zoom : .slack
    let fixture = family == .zoom ? Fixture() : slackFixture(control: .missing)
    fixture.identifier = nil
    fixture.refuseSetup = condition == "zoomTimeout"
    let response = fixture.response
    fixture.response = { f, node, attribute in
      if condition == "zoomDeadline", attribute == "AXWindows" {
        f.instant = f.instant.advanced(by: .seconds(2))
      }
      if condition == "slackPartial", attribute == "AXChildren" { return .failed }
      if condition == "slackMalformed", attribute == "AXDOMClassList" {
        return .value(SlackHuddleWindow.leaveClass as CFString)
      }
      if condition == "zoomMalformed", attribute == "AXIdentifier" {
        return .value(NSNumber(value: 1))
      }
      return response?(f, node, attribute)
    }
    var access = fixture.access
    if condition == "slackWake" {
      access.wake = { _, _ in
        .init(
          roleError: .cannotComplete, roleReadExhausted: false, manual: nil, manualEnabled: false)
      }
    }
    #expect(
      Reader.callWindowSnapshot(family: family, appPID: fixture.pid, access: access).continuity
        == .unknown)
  }

  @Test("Shared Slack search accepts only the real button role", arguments: [true, false])
  func slackSearchRole(button: Bool) {
    let fixture = slackFixture(
      control: .value([SlackHuddleWindow.leaveClass] as CFArray),
      role: button ? "AXButton" : "AXPopUpButton", title: "workspace")
    let evidence = Reader.callWindowSnapshot(
      family: .slack, appPID: fixture.pid, access: fixture.access
    ).startEvidence
    #expect(evidence == (button ? .call(family: .slack, room: "pid-70000") : .none))
  }

  @Test("Malformed Slack class data remains uncertainty")
  func slackMalformedControl() {
    let fixture = slackFixture(control: .value(SlackHuddleWindow.leaveClass as CFString))
    #expect(
      Reader.callWindowSnapshot(family: .slack, appPID: fixture.pid, access: fixture.access)
        .startEvidence == .unknown)
  }

  @Test("A partial Slack traversal remains uncertainty")
  func slackPartialSearch() {
    let fixture = Fixture()
    fixture.response = { _, _, attribute in attribute == "AXChildren" ? .failed : nil }
    #expect(
      Reader.callWindowSnapshot(family: .slack, appPID: fixture.pid, access: fixture.access)
        .startEvidence == .unknown)
  }

  @Test(
    "Slack title fallback stays authoritative after missing or failed control reads",
    arguments: [true, false])
  func slackTitleFallback(malformed: Bool) {
    let control: Reader.CopyResult =
      malformed
      ? .value(SlackHuddleWindow.leaveClass as CFString) : .missing
    let fixture = slackFixture(control: control, title: "Huddle")
    #expect(
      Reader.callWindowSnapshot(family: .slack, appPID: fixture.pid, access: fixture.access)
        .startEvidence
        == .call(family: .slack, room: "pid-70000"))
  }

  @Test("A later Slack control still wins earlier window uncertainty")
  func slackPositiveAfterFailure() {
    let fixture = Fixture()
    let bad = AXUIElementCreateApplication(70_003)
    fixture.windows = [bad, fixture.window]
    fixture.response = { rig, node, attribute in
      if CFEqual(node, bad) { return attribute == "AXRole" ? .failed : .missing }
      if attribute == "AXRole", CFEqual(node, rig.page) { return .value("AXButton" as CFString) }
      if attribute == "AXDOMClassList" { return .value([SlackHuddleWindow.leaveClass] as CFArray) }
      return nil
    }
    #expect(
      Reader.callWindowSnapshot(family: .slack, appPID: fixture.pid, access: fixture.access)
        .startEvidence
        == .call(family: .slack, room: "pid-70000"))
  }

  @Test("Slack wake refusals do not become negative scans or send later messages")
  func slackWakeAcceptance() {
    let reports = [
      AccessibilityWake.Report(
        roleError: .cannotComplete, roleReadExhausted: false,
        manual: false, manualEnabled: false),
      AccessibilityWake.Report(
        roleError: .success, roleReadExhausted: true,
        manual: false, manualEnabled: false),
      AccessibilityWake.Report(
        roleError: .success, roleReadExhausted: false,
        manual: nil, manualEnabled: false),
      AccessibilityWake.Report(
        roleError: .success, roleReadExhausted: false,
        manual: true, manualEnabled: false),
    ]
    for report in reports {
      let fixture = Fixture()
      var access = fixture.access
      access.wake = { _, _ in report }
      #expect(
        Reader.callWindowSnapshot(family: .slack, appPID: fixture.pid, access: access).startEvidence
          == .unknown)
      #expect(fixture.messages.isEmpty)
    }
  }

  @Test("Other calling apps keep immediate microphone-based evidence")
  func legacyNativeEvidence() {
    let fixture = Fixture()
    var access = fixture.access
    access.wake = { _, _ in
      Issue.record("Legacy native rule must not perform wake work")
      return AccessibilityWake.Report(
        roleError: .cannotComplete, roleReadExhausted: false,
        manual: nil, manualEnabled: false)
    }
    access.regularTeamsPIDs = {
      Issue.record("Legacy native rule must not enumerate Teams")
      return []
    }
    #expect(
      Reader.nativeCallSnapshot(family: .facetime, holderPID: fixture.pid, access: access)
        .startEvidence
        == .call(family: .facetime, room: "pid-70000"))
    #expect(fixture.messages.isEmpty)
  }

  func teamsFixture(
    identifier: Reader.CopyResult = .value("hangup-button" as CFString),
    role: String = "AXButton", depth: Int = 16, home: Bool = false
  ) -> Fixture {
    let fixture = Fixture()
    if home {
      fixture.response = { f, node, attribute in
        if CFEqual(node, f.window) {
          switch attribute {
          case "AXRole": return .value("AXWindow" as CFString)
          case "AXMinimized": return .value(kCFBooleanFalse)
          case "AXChildren": return .value([f.page] as CFArray)
          default: return nil
          }
        }
        guard CFEqual(node, f.page) else { return nil }
        switch attribute {
        case "AXRole": return .value("AXTable" as CFString)
        case "AXTitle", "AXDescription": return .value("Meet navigation" as CFString)
        case "AXDOMIdentifier": return .value("" as CFString)
        case "AXChildren": return .missing
        default: return nil
        }
      }
      return fixture
    }
    let nodes =
      [fixture.window] + (1...depth).map { AXUIElementCreateApplication(Int32(71_000 + $0)) }
    fixture.response = { _, node, attribute in
      guard let index = nodes.firstIndex(where: { CFEqual($0, node) }) else { return nil }
      switch attribute {
      case "AXRole": return .value((index == depth ? role : "AXGroup") as CFString)
      case "AXChildren":
        return index < depth ? .value([nodes[index + 1]] as CFArray) : .missing
      case "AXDOMIdentifier": return identifier
      default: return nil
      }
    }
    return fixture
  }

  @Test(
    "A completely recognized Teams home window is not a new weak Ask",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4142"))
  func teamsHomeIsNotStartEvidence() {
    let fixture = teamsFixture(home: true)
    #expect(
      Reader.nativeCallSnapshot(family: .teams, holderPID: fixture.pid, access: fixture.access)
        .startEvidence
        == .none)
  }

  @Test("Teams home-only continuity is ended with exact-handle bounds")
  func teamsHomeSnapshot() {
    let fixture = teamsFixture(home: true)
    #expect(
      Reader.nativeCallSnapshot(family: .teams, holderPID: fixture.pid, access: fixture.access)
        == .init(startEvidence: .none, continuity: .ended(family: .teams, room: "pid-70000")))
    #expect(fixture.refused.isEmpty)
  }

  @Test(
    "A Teams hang-up control wins home or uncertainty in other windows", arguments: [true, false])
  func teamsOngoingWinsHome(homeFirst: Bool) {
    let fixture = teamsFixture(home: true)
    let callWindow = AXUIElementCreateApplication(85_001)
    let button = AXUIElementCreateApplication(85_002)
    fixture.windows = homeFirst ? [fixture.window, callWindow] : [callWindow, fixture.window]
    let response = fixture.response
    fixture.response = { f, node, attribute in
      if CFEqual(node, callWindow) {
        if attribute == "AXRole" { return .failed }
        if attribute == "AXChildren" { return .value([button] as CFArray) }
        return .missing
      }
      if CFEqual(node, button) {
        switch attribute {
        case "AXRole": return .value("AXButton" as CFString)
        case "AXDOMIdentifier": return .value("hangup-button" as CFString)
        default: return .missing
        }
      }
      return response?(f, node, attribute)
    }
    #expect(
      Reader.nativeCallSnapshot(family: .teams, holderPID: fixture.pid, access: fixture.access)
        == .init(
          startEvidence: .call(family: .teams, room: "pid-70000"),
          continuity: .ongoing(family: .teams, room: "pid-70000")))
  }

  @Test(
    "Teams home cannot cover unknown additional windows or a prejoin preview",
    arguments: [true, false])
  func teamsHomeWithUnrecognizedState(preview: Bool) {
    let fixture = teamsFixture(home: true)
    let other = AXUIElementCreateApplication(85_001)
    let response = fixture.response
    if !preview { fixture.windows.append(other) }
    fixture.response = { f, node, attribute in
      if preview, CFEqual(node, f.page), attribute == "AXChildren" {
        return .value([other] as CFArray)
      }
      if CFEqual(node, other) {
        switch attribute {
        case "AXRole": return .value((preview ? "AXButton" : "AXWindow") as CFString)
        case "AXDOMIdentifier": return .value("prejoin-join-button" as CFString)
        case "AXMinimized": return .value(kCFBooleanFalse)
        default: return .missing
        }
      }
      return response?(f, node, attribute)
    }
    #expect(
      Reader.nativeCallSnapshot(family: .teams, holderPID: fixture.pid, access: fixture.access)
        == .init(startEvidence: .microphoneOnly(family: .teams, room: "pid-70000")))
  }

  @Test(
    "Teams home with masked, unreadable, unsupported or changing scope remains uncertain",
    arguments: [
      "minimized", "missingMinimized", "partial", "expired", "windowChange",
      "ownerChange", "empty", "locale", "malformed",
    ])
  func teamsUncertainHome(_ condition: String) {
    let fixture = teamsFixture(home: true)
    let response = fixture.response
    var windowReads = 0
    fixture.response = { f, node, attribute in
      if attribute == "AXWindows" {
        windowReads += 1
        if condition == "empty" || (condition == "windowChange" && windowReads == 2) {
          return .value([] as CFArray)
        }
      }
      if CFEqual(node, f.window), attribute == "AXMinimized" {
        if condition == "minimized" { return .value(kCFBooleanTrue) }
        if condition == "missingMinimized" { return .missing }
      }
      if CFEqual(node, f.page) {
        if attribute == "AXChildren", condition == "partial" { return .failed }
        if attribute == "AXDescription" {
          if condition == "expired" { f.instant = f.instant.advanced(by: .seconds(2)) }
          if condition == "locale" { return .value("Unsupported home label" as CFString) }
          if condition == "malformed" { return .value(NSNumber(value: 1)) }
        }
      }
      return response?(f, node, attribute)
    }
    var access = fixture.access
    var ownerReads = 0
    access.regularTeamsPIDs = {
      ownerReads += 1
      return condition == "ownerChange" && ownerReads > 1 ? [] : [fixture.pid]
    }
    #expect(
      Reader.nativeCallSnapshot(family: .teams, holderPID: fixture.pid, access: access)
        == .init(startEvidence: .microphoneOnly(family: .teams, room: "pid-70000")))
  }

  @Test(
    "Unsupported nested Teams scopes prevent end while preserving positive call proof",
    arguments: ["AXSheet", "AXWindow", "AXWebArea", "AXDialog"])
  func teamsHomeUnsupportedScope(_ role: String) {
    for ongoing in [false, true] {
      let fixture = teamsFixture(home: true)
      let nested = AXUIElementCreateApplication(85_003)
      let button = AXUIElementCreateApplication(85_004)
      let response = fixture.response
      fixture.response = { f, node, attribute in
        if CFEqual(node, f.window), attribute == "AXChildren" {
          return .value([f.page, nested] as CFArray)
        }
        if CFEqual(node, nested) {
          if attribute == "AXRole" { return .value(role as CFString) }
          if attribute == "AXChildren", ongoing { return .value([button] as CFArray) }
          return .missing
        }
        if CFEqual(node, button) {
          if attribute == "AXRole" { return .value("AXButton" as CFString) }
          if attribute == "AXDOMIdentifier" { return .value("hangup-button" as CFString) }
          return .missing
        }
        return response?(f, node, attribute)
      }
      let expected: Reader.Snapshot =
        ongoing
        ? .init(
          startEvidence: .call(family: .teams, room: "pid-70000"),
          continuity: .ongoing(family: .teams, room: "pid-70000"))
        : .init(startEvidence: .microphoneOnly(family: .teams, room: "pid-70000"))
      #expect(
        Reader.nativeCallSnapshot(family: .teams, holderPID: fixture.pid, access: fixture.access)
          == expected)
    }
  }

  /// The captured new-Teams home path (#4142): window > 4 groups > scroll area > one web area
  /// > groups > "Meet navigation" table. The dialog subroles are synthetic, not observed live.
  @Test(
    "Teams home inside its one structural web document ends; other web or dialog scopes do not",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4142"),
    arguments: [
      "actual", "secondWebArea", "nestedWebArea", "offPathWebArea", "dialog",
      "alertDialog", "unreadableSubrole",
    ])
  func teamsWebDocumentHome(_ condition: String) {
    let fixture = teamsFixture(home: true)
    let ids = (0..<10).map { AXUIElementCreateApplication(Int32(86_000 + $0)) }
    let (groups, scroll, web, inner, extraWeb) = (Array(ids[0..<4]), ids[4], ids[5], ids[6], ids[7])
    let offPath = ids[8]
    fixture.response = { f, node, attribute in
      func role(_ value: String, _ children: [AXUIElement]) -> Reader.CopyResult {
        attribute == "AXRole"
          ? .value(value as CFString)
          : attribute == "AXChildren" && !children.isEmpty ? .value(children as CFArray) : .missing
      }
      if CFEqual(node, f.window) {
        if attribute == "AXMinimized" { return .value(kCFBooleanFalse) }
        return role("AXWindow", [groups[0]])
      }
      for (index, group) in groups.enumerated() where CFEqual(node, group) {
        let next =
          index < 3 ? groups[index + 1] : (condition == "offPathWebArea" ? offPath : scroll)
        return role(
          "AXGroup", condition == "secondWebArea" && index == 3 ? [next, extraWeb] : [next])
      }
      if CFEqual(node, offPath) { return role("AXButton", [web]) }
      if CFEqual(node, scroll) { return role("AXScrollArea", [web]) }
      if CFEqual(node, web) {
        return role("AXWebArea", condition == "nestedWebArea" ? [inner, extraWeb] : [inner])
      }
      if CFEqual(node, extraWeb) { return role("AXWebArea", []) }
      if CFEqual(node, inner) {
        if attribute == "AXSubrole" {
          switch condition {
          case "dialog": return .value("AXApplicationDialog" as CFString)
          case "alertDialog": return .value("AXApplicationAlertDialog" as CFString)
          case "unreadableSubrole": return .failed
          default: return .missing
          }
        }
        return role("AXGroup", [f.page])
      }
      guard CFEqual(node, f.page) else { return nil }
      switch attribute {
      case "AXRole": return .value("AXTable" as CFString)
      case "AXTitle", "AXDescription": return .value("Meet navigation" as CFString)
      default: return .missing
      }
    }
    let expected: Reader.Snapshot =
      condition == "actual"
      ? .init(startEvidence: .none, continuity: .ended(family: .teams, room: "pid-70000"))
      : .init(startEvidence: .microphoneOnly(family: .teams, room: "pid-70000"))
    #expect(
      Reader.nativeCallSnapshot(family: .teams, holderPID: fixture.pid, access: fixture.access)
        == expected)
  }

  @Test(
    "A Teams home marker before unsearched descendants cannot establish end",
    arguments: [true, false])
  func teamsHomeTraversalCutoff(depth: Bool) {
    let fixture = teamsFixture(home: true)
    let nodes = (0..<(depth ? 34 : 800)).map { AXUIElementCreateApplication(Int32(86_000 + $0)) }
    let response = fixture.response
    fixture.response = { f, node, attribute in
      if CFEqual(node, f.page), attribute == "AXChildren" {
        return .value((depth ? [nodes[0]] : nodes) as CFArray)
      }
      if let index = nodes.firstIndex(where: { CFEqual($0, node) }) {
        if attribute == "AXRole" { return .value("AXGroup" as CFString) }
        if attribute == "AXChildren", depth, index + 1 < nodes.count {
          return .value([nodes[index + 1]] as CFArray)
        }
        return .missing
      }
      return response?(f, node, attribute)
    }
    #expect(
      Reader.nativeCallSnapshot(family: .teams, holderPID: fixture.pid, access: fixture.access)
        == .init(startEvidence: .microphoneOnly(family: .teams, room: "pid-70000")))
  }

  @Test("Teams owner selection prefers its own regular holder, otherwise only one distinct owner")
  func teamsOwnerSelection() {
    #expect(Reader.teamsOwnerPID(holderPID: 7, regularTeamsPIDs: []) == nil)
    #expect(Reader.teamsOwnerPID(holderPID: 7, regularTeamsPIDs: [8, 9]) == nil)
    #expect(Reader.teamsOwnerPID(holderPID: 7, regularTeamsPIDs: [8, 8]) == 8)
    #expect(Reader.teamsOwnerPID(holderPID: 7, regularTeamsPIDs: [8, 7, 9]) == 7)
  }

  @Test(
    "A depth16 Teams button proves a call using the owner but preserves microphone holder identity")
  func teamsCallProof() {
    let fixture = teamsFixture()
    var access = fixture.access
    let wake = access.wake
    var woke: [Int32] = []
    let owner = AXUIElementCreateApplication(72_000)
    var windowRequests: [AXUIElement] = []
    let response = fixture.response
    fixture.response = { rig, node, attribute in
      if attribute == "AXWindows" {
        windowRequests.append(node)
        return CFEqual(node, owner) ? .value(rig.windows as CFArray) : .failed
      }
      return response?(rig, node, attribute)
    }
    access.regularTeamsPIDs = { [72_000] }
    access.wake = { pid, seconds in
      woke.append(pid)
      return wake(pid, seconds)
    }
    #expect(
      Reader.nativeCallSnapshot(family: .teams, holderPID: fixture.pid, access: access)
        .startEvidence
        == .call(family: .teams, room: "pid-70000"))
    #expect(woke == [72_000])
    #expect(windowRequests.count == 1)
    #expect(windowRequests.allSatisfy { CFEqual($0, owner) })
    #expect(fixture.refused.isEmpty, "Every exact descendant handle must receive its timeout")
  }

  @Test("Teams proof never comes from a near identifier, a label or a non-button")
  func teamsExactControl() {
    for (role, identifier) in [
      ("AXPopUpButton", "hangup-button"), ("AXButton", "hangup-button-more-options"),
      ("AXButton", "Leave"), ("AXButton", "Hangup-button"),
    ] {
      let fixture = teamsFixture(identifier: .value(identifier as CFString), role: role)
      fixture.title = "hangup-button"
      #expect(
        Reader.nativeCallSnapshot(family: .teams, holderPID: fixture.pid, access: fixture.access)
          .startEvidence
          == .microphoneOnly(family: .teams, room: "pid-70000"))
    }
  }

  @Test("Ambiguous or missing Teams owners retain Ask evidence without touching Accessibility")
  func teamsUnresolvedOwner() {
    let candidates: [[Int32]] = [[], [72_000, 72_001]]
    for pids in candidates {
      let fixture = teamsFixture()
      var access = fixture.access
      access.regularTeamsPIDs = { pids }
      access.wake = { _, _ in
        Issue.record("Unresolved owner must not wake an app")
        return AccessibilityWake.Report(
          roleError: .cannotComplete, roleReadExhausted: false,
          manual: nil, manualEnabled: false)
      }
      #expect(
        Reader.nativeCallSnapshot(family: .teams, holderPID: fixture.pid, access: access)
          .startEvidence
          == .microphoneOnly(family: .teams, room: "pid-70000"))
      #expect(fixture.messages.isEmpty)
    }
  }

  @Test("Unreadable, malformed, partial and late Teams scans never grant automatic proof")
  func teamsUnprovenScan() {
    for failure in [
      "wake", "windows", "partial", "malformed", "deadline", "timeoutSetup", "lateRead",
    ] {
      let fixture = teamsFixture()
      let response = fixture.response
      fixture.response = { rig, node, attribute in
        if failure == "windows", attribute == "AXWindows" { return .failed }
        if failure == "partial", attribute == "AXChildren" { return .failed }
        if failure == "malformed", attribute == "AXDOMIdentifier" {
          return .value(["hangup-button"] as CFArray)
        }
        if failure == "lateRead", attribute == "AXDOMIdentifier" {
          rig.instant = rig.instant.advanced(by: .seconds(2))
        }
        return response?(rig, node, attribute)
      }
      fixture.refuseSetup = failure == "timeoutSetup"
      var access = fixture.access
      let wake = access.wake
      access.wake = { pid, seconds in
        if failure == "deadline" { fixture.instant = fixture.instant.advanced(by: .seconds(2)) }
        if failure == "wake" {
          return AccessibilityWake.Report(
            roleError: .cannotComplete, roleReadExhausted: false,
            manual: nil, manualEnabled: false)
        }
        return wake(pid, seconds)
      }
      #expect(
        Reader.nativeCallSnapshot(family: .teams, holderPID: fixture.pid, access: access)
          .startEvidence
          == .microphoneOnly(family: .teams, room: "pid-70000"), "Failure: \(failure)")
      if ["wake", "deadline", "timeoutSetup"].contains(failure) {
        #expect(fixture.messages.isEmpty, "Must not message after refusal: \(failure)")
      }
    }
  }

  @Test("A valid later Teams control wins an earlier unreadable window")
  func teamsPositiveAfterUncertainty() {
    let fixture = teamsFixture()
    let bad = AXUIElementCreateApplication(72_000)
    fixture.windows = [bad, fixture.window]
    let response = fixture.response
    fixture.response = { rig, node, attribute in
      if CFEqual(node, bad) { return .failed }
      return response?(rig, node, attribute)
    }
    #expect(
      Reader.nativeCallSnapshot(family: .teams, holderPID: fixture.pid, access: fixture.access)
        .startEvidence
        == .call(family: .teams, room: "pid-70000"))
  }

  @Test("Teams depth and node limits cannot turn unsearched descendants into call proof")
  func teamsTraversalLimits() {
    let deep = teamsFixture(depth: 33)
    #expect(
      Reader.nativeCallSnapshot(family: .teams, holderPID: deep.pid, access: deep.access)
        .startEvidence
        == .microphoneOnly(family: .teams, room: "pid-70000"))
    let wide = Fixture()
    let children = (1...801).map { AXUIElementCreateApplication(Int32(73_000 + $0)) }
    wide.response = { rig, node, attribute in
      switch attribute {
      case "AXChildren": return CFEqual(node, rig.window) ? .value(children as CFArray) : .missing
      case "AXRole":
        return .value((CFEqual(node, children[800]) ? "AXButton" : "AXGroup") as CFString)
      case "AXDOMIdentifier": return .value("hangup-button" as CFString)
      default: return nil
      }
    }
    #expect(
      Reader.nativeCallSnapshot(family: .teams, holderPID: wide.pid, access: wide.access)
        .startEvidence
        == .microphoneOnly(family: .teams, room: "pid-70000"))
  }

  @Test(
    "Native custom and Ktalk mic-only snapshots resolve without Accessibility; browsers stay unknown"
  )
  func nativeMicOnlyWorksWithoutAccessibility() {
    let fixture = Fixture()
    fixture.ownerBundle = "com.vendor.dialer"
    let untrusted = Reader.Access(
      now: { fixture.instant },
      setTimeout: { _, _ in .success },
      read: { _, _ in .failed },
      wake: { _, _ in
        AccessibilityWake.Report(
          roleError: .success, roleReadExhausted: false, manual: false, manualEnabled: false)
      },
      regularTeamsPIDs: { [] }, isTrusted: { false },
      appOwner: { _, pid in (pid: pid, unambiguous: true) },
      appRun: { pid in
        .init(
          pid: pid, bundleIdentifier: fixture.ownerBundle, birthSeconds: 100, birthMicroseconds: 1)
      })
    let customSnap = Reader.snapshot(
      for: .customApp(bundleID: "com.vendor.dialer"), holderPID: 42, access: untrusted)
    #expect(
      customSnap.startEvidence == .microphoneOnly(family: .custom, room: "custom:com.vendor.dialer")
    )
    #expect(customSnap.owner?.pid == 42)
    fixture.ownerBundle = "kontur.talk"
    let ktalkSnap = Reader.snapshot(for: .callApp(.ktalk), holderPID: 43, access: untrusted)
    #expect(ktalkSnap.startEvidence == .microphoneOnly(family: .ktalk, room: "pid-43"))
    #expect(ktalkSnap.owner?.pid == 43)
    #expect(
      Reader.snapshot(for: .browser(.chrome), holderPID: 44, access: untrusted).startEvidence
        == .unknown)
  }

}
