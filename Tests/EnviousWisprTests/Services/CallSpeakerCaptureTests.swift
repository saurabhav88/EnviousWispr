import ApplicationServices
import Darwin
import EnviousWisprCore
import Foundation
import Testing
import os

@testable import EnviousWisprPipeline
@testable import EnviousWisprServices

/// #4013 chunk 13A: when these fail, a live speaker copy can run forever on a looping or huge
/// tree, copy another web page's content, pass a broken copy off as complete, place a reading
/// at the wrong meeting time, or save names it should not (a repeated view counted as two
/// people, a known shared name forgotten, a withheld reading saved as quiet).
///
/// Trees are SYNTHETIC literal trees read through the same walker the live copy uses.
@Suite("Speaker capture and evidence", .tags(.productOutcome))
struct CallSpeakerCaptureTests {

  /// A literal tree: element ids, their attributes and children. `hashes` lets two elements
  /// share a hash; `failing` makes reads of an attribute fail.
  final class Tree {
    var roles: [Int: String] = [:]
    var texts: [Int: [CallAXAttribute: String]] = [:]
    var classes: [Int: [String]] = [:]
    var children: [Int: [Int]] = [:]
    var hashes: [Int: Int] = [:]
    /// An application element's menu bar.
    var menuBars: [Int: Int] = [:]
    /// Elements whose every read costs this much extra time.
    var slow: Set<Int> = []
    var slowRead: Duration = .milliseconds(30)
    var extra: Duration = .zero
    var failing: Set<String> = []
    /// Every `id.attribute` the walk asked for.
    var queried: Set<String> = []
    /// Every batched message, in order: the element and the attributes asked together.
    var batches: [(Int, [String])] = []
    var ticks = 0
    var tickPerRead: Duration = .zero
    let start = ContinuousClock.now

    /// One attribute's answer; asking costs a tick per message, not per attribute.
    private func answer(_ id: Int, _ attribute: CallAXAttribute) -> CallAXRead<Int> {
      queried.insert("\(id).\(attribute.rawValue)")
      if failing.contains("\(id).\(attribute.rawValue)") { return .failed }
      switch attribute {
      case .role: return roles[id].map { .text($0) } ?? .missing
      case .children: return .elements(children[id] ?? [])
      case .menuBar: return menuBars[id].map { .elements([$0]) } ?? .missing
      case .domClassList: return classes[id].map { .texts($0) } ?? .missing
      case .size: return .missing
      default: return texts[id]?[attribute].map { .text($0) } ?? .missing
      }
    }

    /// One message to the app: the clock advances once, however many attributes it asks.
    private func message(_ id: Int) {
      ticks += 1
      if slow.contains(id) { extra += slowRead }
    }

    func access() -> CallAXTreeAccess<Int> {
      CallAXTreeAccess<Int>(
        read: { [self] id, attribute in
          message(id)
          return answer(id, attribute)
        },
        readMany: { [self] id, attributes in
          message(id)
          batches.append((id, attributes.map(\.rawValue)))
          return attributes.map { answer(id, $0) }
        },
        hash: { [self] in hashes[$0] ?? $0 }, same: { $0 == $1 },
        now: { [self] in start.advanced(by: tickPerRead * ticks + extra) })
    }

    func node(_ id: Int, _ role: String = "AXGroup", children kids: [Int] = []) {
      roles[id] = role
      children[id] = kids
    }
  }

  private func capture(
    _ tree: Tree, windows: [Int] = [1], bounds: CallAXBounds = .standard,
    policy: CallAXCapturePolicy = .standard, keepPage: @escaping (String) -> Bool = { _ in true },
    app: Int? = nil
  ) -> CallAXCapture {
    var host: UInt64 = 100
    return CallSpeakerCapture.capture(
      windows: windows, access: tree.access(), bounds: bounds, policy: policy, keepPage: keepPage,
      app: app,
      hostTime: {
        host += 10
        return host
      })
  }

  // MARK: - Walking

  /// SURVEY shape (Zoom Workplace, 2026-10-29, `zoom-1on1-findings-2026-10-29.md`): Apple's menu,
  /// then the app menu, whose "Switch account" and "Sign out" items each open a submenu of
  /// accounts; only the first holds `addAccount:`. Titles here are SYNTHETIC.
  private func accountMenuTree(checked: Bool = true) -> Tree {
    let tree = Tree()
    tree.node(1, "AXWindow")
    tree.node(99, "AXApplication")
    tree.menuBars[99] = 100
    tree.node(100, "AXMenuBar", children: [101, 102])
    tree.node(101, "AXMenuBarItem")
    tree.node(102, "AXMenuBarItem", children: [103])
    tree.node(103, "AXMenu", children: [104, 105, 106])
    tree.node(104, "AXMenuItem")
    tree.node(105, "AXMenuItem", children: [107])
    tree.node(106, "AXMenuItem", children: [111])
    tree.node(107, "AXMenu", children: [108, 109, 110])
    tree.node(108, "AXMenuItem")
    tree.texts[108] = [
      .identifier: "menuItemDidClicked:", .title: "Saurabh A Vaish(saurabh@example.com)",
    ]
    if checked { tree.texts[108]?[.markChar] = "\u{2713}" }
    tree.node(109, "AXMenuItem")
    tree.node(110, "AXMenuItem")
    tree.texts[110] = [.identifier: "addAccount:"]
    tree.node(111, "AXMenu", children: [112, 113])
    tree.node(112, "AXMenuItem")
    tree.texts[112] = [
      .identifier: "menuItemDidClicked:", .title: "Other Name(o@example.com)",
      .markChar: "\u{2713}",
    ]
    tree.node(113, "AXMenuItem")
    tree.texts[113] = [.identifier: "signOutAllAccounts:"]
    return tree
  }

  @Test("Zoom's checked account is read from its menu bar inside the copy, never pressed")
  func accountMenu() {
    let read = capture(accountMenuTree(), policy: .zoomApp, app: 99)
    #expect(read.accountTitles == ["Saurabh A Vaish(saurabh@example.com)"])
    #expect(read.completeness == .complete)
    // Other surfaces never read it; an unchecked account is no account.
    #expect(capture(accountMenuTree(), policy: .standard, app: 99).accountTitles == nil)
    #expect(capture(accountMenuTree(), policy: .zoomApp).accountTitles == nil)
    // An app with no menu bar has no account to read.
    let noBar = accountMenuTree()
    noBar.menuBars = [:]
    #expect(capture(noBar, policy: .zoomApp, app: 99).accountTitles == nil)
    #expect(capture(accountMenuTree(checked: false), policy: .zoomApp, app: 99).accountTitles == [])
    // A menu that cannot be read whole gives no account and leaves the call's copy as it was:
    // a failed list, a failed title, a failed mark, or another account entry (the unchecked
    // one beside the checked one) whose identifier could not be read.
    for failing in [
      "99.AXMenuBar", "100.AXChildren", "103.AXChildren", "105.AXChildren", "108.AXTitle",
      "108.AXMenuItemMarkChar", "109.AXIdentifier",
    ] {
      let tree = accountMenuTree()
      tree.failing = [failing]
      let copy = capture(tree, policy: .zoomApp, app: 99)
      #expect(copy.accountTitles == nil, "\(failing)")
      #expect(copy.completeness == .complete, "\(failing)")
    }
    // A submenu longer than the cap is not read at all.
    let long = accountMenuTree()
    long.children[107] = [108, 109, 110] + Array(200..<(200 + CallAccountMenu.maximumItems))
    for id in 200..<(200 + CallAccountMenu.maximumItems) { long.node(id, "AXMenuItem") }
    #expect(capture(long, policy: .zoomApp, app: 99).accountTitles == nil)
    // A slow menu after a quick call copy: the copy and its time stand, the account is unknown.
    let slowMenu = accountMenuTree()
    slowMenu.slow = Set(99...113)
    let quick = capture(slowMenu, policy: .zoomApp, app: 99)
    #expect(quick.completeness == .complete)
    #expect(quick.accountTitles == nil)
    // A spent budget reads no menu at all.
    let slow = accountMenuTree()
    slow.tickPerRead = .milliseconds(50)
    let late = capture(
      slow, bounds: CallAXBounds(maxNodes: 1_000, maxDepth: 64, budget: .milliseconds(100)),
      policy: .zoomApp, app: 99)
    #expect(late.accountTitles == nil)
  }

  @Test("a full small tree is complete; a missing optional attribute is not a failure")
  func completeTree() {
    let tree = Tree()
    tree.node(1, "AXWindow", children: [2, 3])
    tree.node(2, "AXButton")
    tree.node(3, "AXStaticText")
    tree.texts[3] = [.value: "Alex Rivera"]
    let copy = capture(tree)
    #expect(copy.completeness == .complete)
    #expect(copy.windows.first?.root.allNodes.count == 3)
    #expect(copy.windows.first?.root.children.last?.value == "Alex Rivera")
    #expect(copy.readEndHostTime > copy.readStartHostTime)
  }

  @Test("the node, depth and time bounds each stop the copy as truncated")
  func boundsTruncate() {
    let wide = Tree()
    wide.node(1, "AXWindow", children: Array(2...50))
    for id in 2...50 { wide.node(id) }
    #expect(
      capture(wide, bounds: CallAXBounds(maxNodes: 10, maxDepth: 64, budget: .seconds(5)))
        .completeness == .truncated)

    let deep = Tree()
    for id in 1...20 { deep.node(id, children: id < 20 ? [id + 1] : []) }
    #expect(
      capture(deep, bounds: CallAXBounds(maxNodes: 1_000, maxDepth: 5, budget: .seconds(5)))
        .completeness == .truncated)

    let slow = Tree()
    slow.tickPerRead = .milliseconds(10)
    slow.node(1, "AXWindow", children: Array(2...40))
    for id in 2...40 { slow.node(id) }
    #expect(
      capture(slow, bounds: CallAXBounds(maxNodes: 1_000, maxDepth: 64, budget: .milliseconds(100)))
        .completeness == .truncated)
  }

  @Test("a single slow last element still makes the copy truncated")
  func slowLastLeaf() {
    let tree = Tree()
    tree.node(1, "AXWindow")
    // Each message advances the clock 50 ms: the one element's messages end past 100 ms.
    tree.tickPerRead = .milliseconds(50)
    #expect(
      capture(tree, bounds: CallAXBounds(maxNodes: 1_000, maxDepth: 64, budget: .milliseconds(100)))
        .completeness == .truncated)
  }

  @Test("once the budget is spent the app is asked nothing more")
  func noReadsPastBudget() {
    let tree = Tree()
    tree.node(1, "AXWindow", children: Array(2...40))
    for id in 2...40 { tree.node(id) }
    tree.tickPerRead = .milliseconds(10)
    let copy = capture(
      tree, bounds: CallAXBounds(maxNodes: 1_000, maxDepth: 64, budget: .milliseconds(100)))
    #expect(copy.completeness == .truncated)
    // Ten messages fit the budget; the message that finds it spent is not sent.
    #expect(tree.ticks <= 10)
  }

  @Test("a failed role, children or optional read makes the copy unreadable")
  func failedReadsAreUnreadable() {
    for failing in ["2.AXRole", "1.AXChildren", "2.AXTitle"] {
      let tree = Tree()
      tree.node(1, "AXWindow", children: [2])
      tree.node(2)
      tree.failing = [failing]
      #expect(capture(tree).completeness == .unreadable, "\(failing)")
    }
  }

  @Test("a cycle is copied once; elements sharing a hash are still each copied")
  func cyclesAndCollisions() {
    let tree = Tree()
    tree.node(1, "AXWindow", children: [2, 3, 4])
    tree.node(2, children: [1])
    tree.node(3, children: [2])
    tree.node(4)
    tree.hashes = [1: 7, 2: 7, 3: 7, 4: 7]
    let copy = capture(tree)
    #expect(copy.completeness == .complete)
    #expect(copy.windows.first?.root.allNodes.count == 4)
  }

  @Test("only the meeting page is copied below its own node, and kept as a page")
  func onlyTheMeetingPage() {
    let tree = Tree()
    tree.node(1, "AXWindow", children: [2, 5])
    tree.node(2, "AXWebArea", children: [3])
    tree.texts[2] = [.url: "https://meet.google.com/abc-defg-hij"]
    tree.node(3, "AXStaticText")
    tree.node(5, "AXWebArea", children: [6])
    tree.texts[5] = [.url: "https://mail.google.com/"]
    tree.node(6, "AXStaticText")
    tree.texts[6] = [.value: "an email"]
    let copy = capture(tree) { CallSpeakerSurfaceChoice.isMeetingPage($0, family: .googleMeet) }
    #expect(copy.completeness == .complete)
    #expect(copy.documents.map(\.url) == ["https://meet.google.com/abc-defg-hij"])
    let mail = copy.windows.first?.root.children.last
    #expect(mail?.role == "AXWebArea")
    #expect(mail?.children.isEmpty == true, "the other page's content is not copied")
  }

  /// #4248: the Teams app's microphone button is found by its DOM id, so the copy must carry it.
  @Test("a button's DOM id is copied; other roles and the Zoom app never read it")
  func domIdentifier() {
    let tree = Tree()
    tree.node(1, "AXWindow", children: [2, 3, 4])
    tree.node(2, "AXButton")
    tree.texts[2] = [.domIdentifier: "microphone-button"]
    tree.node(3, "AXButton")
    tree.node(4, "AXGroup")
    tree.texts[4] = [.domIdentifier: "roster"]
    let copy = capture(tree)
    #expect(copy.completeness == .complete)
    let kids = copy.windows.first?.root.children ?? []
    #expect(kids.map(\.domIdentifier) == ["microphone-button", nil, nil])
    #expect(tree.queried.contains("2.AXDOMIdentifier"))
    #expect(tree.queried.contains("3.AXDOMIdentifier"), "a missing id is asked and stays missing")
    #expect(tree.queried.contains("4.AXDOMIdentifier") == false)
    #expect(tree.queried.contains("1.AXDOMIdentifier") == false)

    // The Zoom app is native: it is never asked.
    let zoom = Tree()
    zoom.node(1, "AXWindow", children: [2])
    zoom.node(2, "AXButton")
    zoom.texts[2] = [.domIdentifier: "microphone-button", .identifier: "audio"]
    let zoomCopy = capture(zoom, policy: .zoomApp)
    #expect(zoomCopy.windows.first?.root.children.first?.domIdentifier == nil)
    #expect(zoom.queried.contains("2.AXDOMIdentifier") == false)

    // A failed read makes the copy unreadable, like any other attribute.
    tree.queried = []
    tree.failing = ["2.AXDOMIdentifier"]
    #expect(capture(tree).completeness == .unreadable)
  }

  /// #4248 Teams timing run (2026-10-31): the Teams app draws its meeting window as a web page
  /// at `https://teams.live.com/v2/`, which is no meeting link, so the meeting-page filter left
  /// the microphone button uncopied and every mute reading was unknown.
  @Test("the Teams app's own pages are read; browsers still read only meeting pages")
  func teamsAppPages() {
    let meet = "https://meet.google.com/abc-defg-hij"
    let cases: [(String, CallAppFamily, CallAppCatalog.Rule, Bool)] = [
      ("https://teams.live.com/v2/", .teams, .callApp(.teams), true),
      ("https://teams.microsoft.com/v2/", .teams, .callWindow(.teams), true),
      // #4436: the company and US government Teams hosts.
      ("https://teams.cloud.microsoft/v2/", .teams, .callApp(.teams), true),
      ("https://gov.teams.microsoft.us/v2/", .teams, .callApp(.teams), true),
      ("https://dod.teams.microsoft.us/v2/", .teams, .callWindow(.teams), true),
      ("https://teams.cloud.microsoft.example.com/v2/", .teams, .callApp(.teams), false),
      ("https://teams.cloud.microsoft/v2/", .teams, .browser(.chrome), false),
      ("https://example.com/v2/", .teams, .callApp(.teams), false),
      ("not a url", .teams, .callApp(.teams), false),
      ("https://teams.live.com/v2/", .teams, .browser(.chrome), false),
      ("https://mail.google.com/", .googleMeet, .browser(.chrome), false),
      (meet, .googleMeet, .browser(.chrome), true),
      ("https://teams.live.com/v2/", .zoom, .callApp(.zoom), false),
    ]
    for (url, family, rule, kept) in cases {
      #expect(
        CallSpeakerSurfaceChoice.keepsPage(url, family: family, rule: rule) == kept,
        "\(url) \(family) \(rule)")
    }
  }

  /// #4248 chunk A: each element is copied in at most three batched messages, and nothing the
  /// policy keeps unread is ever asked (a DOM id off buttons or in Zoom, a filtered page's or a
  /// pruned control's children).
  @Test("each element is read in role-ordered batches; prohibited attributes are never asked")
  func batchedReads() {
    let common = [
      "AXRole", "AXTitle", "AXDescription", "AXValue", "AXIdentifier", "AXDOMClassList", "AXSize",
    ]
    let tree = Tree()
    tree.node(1, "AXWindow", children: [2, 3, 5])
    tree.node(2, "AXButton")
    tree.node(3, "AXWebArea", children: [4])
    tree.texts[3] = [.url: "https://mail.google.com/"]
    tree.node(4, "AXStaticText")
    tree.node(5, "AXWebArea", children: [6])
    tree.texts[5] = [.url: "https://meet.google.com/abc-defg-hij"]
    tree.node(6, "AXStaticText")
    let copy = capture(tree) { CallSpeakerSurfaceChoice.isMeetingPage($0, family: .googleMeet) }
    // The timing receipt's cost counts every message the fake answered and every copied element.
    #expect(copy.cost.messages == tree.ticks)
    #expect(copy.cost.windows.map(\.nodes) == [copy.nodesVisited])
    #expect(
      copy.cost.windows.map(\.messages) == [copy.cost.messages], "one window holds every message")
    // Five elements: five role batches, five role-dependent batches, one kept page's children
    // and the window title read singly.
    #expect(copy.cost.byKind[.common]?.messages == 5)
    #expect(copy.cost.byKind[.dependent]?.messages == 5)
    #expect(copy.cost.byKind[.single]?.messages == 2)
    let asked = tree.batches.map { "\($0.0):\($0.1.joined(separator: ","))" }
    #expect(
      asked == [
        "1:" + common.joined(separator: ","), "1:AXChildren",
        "2:" + common.joined(separator: ","), "2:AXDOMIdentifier,AXChildren",
        "3:" + common.joined(separator: ","), "3:AXURL",
        "5:" + common.joined(separator: ","), "5:AXURL",
        "6:" + common.joined(separator: ","), "6:AXChildren",
      ])
    #expect(
      tree.queried.contains("3.AXChildren") == false, "a filtered page's children are never asked")
    #expect(
      tree.queried.contains("5.AXChildren"), "a kept page's children are read after its address")
    #expect(tree.queried.contains("4.AXRole") == false)

    // Zoom: no DOM id anywhere; a toolbar button's children are never asked.
    let zoom = Tree()
    zoom.node(1, "AXWindow", children: [2])
    zoom.node(2, "AXButton", children: [3])
    zoom.texts[2] = [.identifier: "leave"]
    zoom.node(3, "AXStaticText")
    _ = capture(zoom, policy: .zoomApp)
    #expect(zoom.batches.contains { $0.1.contains("AXDOMIdentifier") } == false)
    #expect(zoom.queried.contains("2.AXChildren") == false)
    #expect(zoom.queried.contains("3.AXRole") == false)
  }

  @Test("a batch answer of the wrong length counts as every attribute failing")
  func batchWrongLength() {
    let tree = Tree()
    tree.node(1, "AXWindow")
    let base = tree.access()
    let short = CallAXTreeAccess<Int>(
      read: base.read,
      readMany: { id, attributes in attributes.dropLast().map { base.read(id, $0) } },
      hash: base.hash, same: base.same, now: base.now)
    var host: UInt64 = 0
    let copy = CallSpeakerCapture.capture(
      windows: [1], access: short, bounds: .standard, keepPage: { _ in true },
      hostTime: {
        host += 1
        return host
      })
    #expect(copy.completeness == .unreadable)
    #expect(copy.failedReads == 7)
  }

  @Test("the live batch decoder keeps each attribute's own answer, by position")
  func liveBatchDecoder() throws {
    func axError(_ error: AXError) throws -> AnyObject {
      var e = error
      return try #require(AXValueCreate(.axError, &e))
    }
    var size = CGSize(width: 40, height: 20)
    let sizeValue = try #require(AXValueCreate(.cgSize, &size))
    let attributes: [CallAXAttribute] = [.role, .title, .description, .value, .size, .domClassList]
    let decoded = CallSpeakerCapture.decodeBatch(
      attributes, status: .success,
      values: [
        "AXButton" as NSString, NSNull(), try axError(.noValue), try axError(.cannotComplete),
        sizeValue,
        ["a", "b"] as NSArray,
      ])
    #expect(
      decoded.map(describe) == [
        "text AXButton", "missing", "missing", "failed", "size 40x20", "texts a,b",
      ])
    #expect(
      CallSpeakerCapture.decodeBatch(attributes, status: .cannotComplete, values: nil).map(describe)
        == Array(repeating: "failed", count: attributes.count))
    #expect(
      CallSpeakerCapture.decodeBatch(attributes, status: .success, values: ["AXButton" as NSString])
        .map(describe) == Array(repeating: "failed", count: attributes.count))
    #expect(
      CallSpeakerCapture.decodeBatch(
        [.title], status: .success, values: [try axError(.attributeUnsupported)]
      )
      .map(describe) == ["missing"])
  }

  private func describe(_ read: CallAXRead<AXUIElement>) -> String {
    switch read {
    case .text(let t): "text \(t)"
    case .texts(let list): "texts \(list.joined(separator: ","))"
    case .size(let w, let h): "size \(Int(w))x\(Int(h))"
    case .elements(let list): "elements \(list.count)"
    case .missing: "missing"
    case .failed: "failed"
    }
  }

  @Test("only the Teams app's copies get the slower-answering bound")
  func teamsAppBounds() {
    #expect(
      CallSpeakerSurfaceChoice.captureBounds(family: .teams, rule: .callApp(.teams)) == .teamsApp)
    #expect(
      CallSpeakerSurfaceChoice.captureBounds(family: .teams, rule: .callWindow(.teams)) == .teamsApp
    )
    #expect(
      CallSpeakerSurfaceChoice.captureBounds(family: .teams, rule: .browser(.chrome)) == .standard)
    #expect(
      CallSpeakerSurfaceChoice.captureBounds(family: .zoom, rule: .callApp(.zoom)) == .standard)
    #expect(CallAXBounds.teamsApp.budget == .milliseconds(1_000))
    #expect(CallAXBounds.teamsApp.maxNodes == CallAXBounds.standard.maxNodes)
  }

  /// #4436: company meetings draw on teams.cloud.microsoft (government: *.teams.microsoft.us),
  /// which the page rule refused before, leaving the button uncopied and the page counted.
  @Test(
    "a Teams app copy through the production page rule reads the mute button",
    arguments: [
      "https://teams.live.com/v2/", "https://teams.cloud.microsoft/v2/",
      "https://gov.teams.microsoft.us/v2/", "https://dod.teams.microsoft.us/v2/",
    ])
  func teamsAppMuteThroughCapture(page: String) {
    // Window "Meeting with Sam" > web page <page> > the self tile and the button.
    let tree = Tree()
    tree.node(1, "AXWindow", children: [2])
    tree.texts[1] = [.title: "Meeting with Sam"]
    tree.node(2, "AXWebArea", children: [3, 4])
    tree.texts[2] = [.url: page]
    tree.node(3, "AXMenuItem")
    tree.texts[3] = [.title: "Myself video, Saurabh Vaish, Muted"]
    tree.node(4, "AXButton")
    tree.texts[4] = [
      .title: "Unmute mic", .description: "Unmute mic", .domIdentifier: "microphone-button",
    ]
    let rule = CallAppCatalog.Rule.callApp(.teams)
    let copy = capture(
      tree, policy: CallSpeakerSurfaceChoice.capturePolicy(family: .teams, rule: rule),
      keepPage: { CallSpeakerSurfaceChoice.keepsPage($0, family: .teams, rule: rule) })
    #expect(copy.completeness == .complete)
    #expect(copy.skippedPages == 0)
    #expect(
      CallSelfMuteReader.read(surface: .teamsApp, capture: copy, rules: .testPackaged) == .muted)
    // The meeting-page filter alone (before #4248) never copies the page: unknown, and the
    // refused page is counted.
    let filtered = capture(
      tree, keepPage: { CallSpeakerSurfaceChoice.isMeetingPage($0, family: .teams) })
    #expect(filtered.skippedPages == 1)
    #expect(
      CallSelfMuteReader.read(surface: .teamsApp, capture: filtered, rules: .testPackaged)
        == .unknown)
  }

  /// #4436: what `skippedPages` counts. A visited page refused for its address counts; a page
  /// with no address and a page inside a refused page do not; a kept page's own refused page
  /// does. Completeness is unchanged.
  @Test("pages refused for their address are counted; addressless and unvisited pages are not")
  func skippedPagesCount() {
    let tree = Tree()
    tree.node(1, "AXWindow", children: [2, 4, 5])
    tree.node(2, "AXWebArea", children: [3])
    tree.texts[2] = [.url: "https://mail.example.com/"]
    tree.node(3, "AXWebArea")
    tree.texts[3] = [.url: "https://inside-refused.example.com/"]
    tree.node(4, "AXWebArea")
    tree.node(5, "AXWebArea", children: [6, 7])
    tree.texts[5] = [.url: "https://meeting.example.com/"]
    tree.node(6, "AXWebArea")
    tree.texts[6] = [.url: "https://ad.example.com/"]
    tree.node(7, "AXStaticText")
    tree.texts[7] = [.value: "Alex"]
    let copy = capture(tree, keepPage: { $0 == "https://meeting.example.com/" })
    #expect(copy.completeness == .complete)
    #expect(copy.skippedPages == 2, "the refused top page and the refused page inside the kept one")
    #expect(capture(tree).skippedPages == 0, "nothing refused")
    // Health counts walks with a refusal, once per walk however many pages were refused.
    var health = CallCaptureHealth()
    health.noteWalk(durationUs: 1, nodes: 1, skippedPages: copy.skippedPages)
    health.noteWalk(durationUs: 1, nodes: 1, skippedPages: 0)
    #expect(health.skippedPageCaptures == 1)
    #expect(health.walkDurationCount == 2)
  }

  // MARK: - Timeline

  @Test("a reading's meeting time is the middle of its reads after the anchor; before it, none")
  func timeline() {
    let base = mach_timebase_info_data_t(numer: 1, denom: 1)
    #expect(
      CallSpeakerTimeline.observationMs(
        readStart: 3_000_000_000, readEnd: 3_002_000_000, anchor: 1_000_000_000, timebase: base)
        == 2_001)
    #expect(
      CallSpeakerTimeline.observationMs(
        readStart: 999_000_000, readEnd: 1_001_000_000, anchor: 1_000_000_000, timebase: base)
        == nil)
    let scaled = mach_timebase_info_data_t(numer: 125, denom: 3)
    #expect(
      CallSpeakerTimeline.observationMs(
        readStart: 24_000_000, readEnd: 24_000_000, anchor: 0, timebase: scaled) == 1_000)
  }

  // MARK: - Accumulation

  private static let good = CallCaptureContext(completeness: .complete, scope: .resolved)

  private func reading(_ names: [(String, Bool)], selfName: String? = nil) -> CallSpeakerReading {
    let participants = names.enumerated().map {
      CallParticipant(
        key: "\($0.offset)", name: $0.element.0, isTalking: $0.element.1,
        isSelf: $0.element.0 == selfName)
    }
    return CallSpeakerReading(
      speaking: names.filter(\.1).map(\.0),
      roster: CallSpeakerRoster(names: names.map(\.0), selfNames: selfName.map { [$0] } ?? []),
      rosterFromParticipantList: false, participants: participants,
      participantIdentityEstablished: true, sharedNames: [])
  }

  @Test("withheld readings add no observation; quiet ones add an empty one")
  func withheldAndQuiet() {
    var log = CallSpeakerAccumulator(surface: .meet, rules: nil, lag: nil)
    log.add(reading([("Alex Rivera", true)]), context: Self.good, observationMs: 1_000)
    log.add(reading([("Alex Rivera", false)]), context: Self.good, observationMs: 1_500)
    log.add(
      reading([("Alex Rivera", true), ("Alex Rivera", false)]), context: Self.good,
      observationMs: 2_000)
    log.add(
      reading([("Priya Shah", true)]),
      context: CallCaptureContext(completeness: .truncated, scope: .resolved), observationMs: 2_500)
    #expect(
      log.log.observations == [
        CallSpeakerObservation(observationMs: 1_000, speaking: ["Alex Rivera"]),
        CallSpeakerObservation(observationMs: 1_500, speaking: []),
      ])
    #expect(log.status == .observed)
  }

  @Test("the roster keeps each name as often as one reading showed it, and keeps self names")
  func rosterAccumulation() {
    var log = CallSpeakerAccumulator(surface: .meet, rules: nil, lag: nil)
    log.add(
      reading([("Alex Rivera", false), ("Sam", false)], selfName: "Sam"), context: Self.good,
      observationMs: 1)
    log.add(reading([("Alex Rivera", false)]), context: Self.good, observationMs: 2)
    #expect(log.log.roster.names == ["Alex Rivera", "Sam"], "a repeated view is one person")
    log.add(
      reading([("Alex Rivera", false), ("Alex Rivera", false)]), context: Self.good,
      observationMs: 3)
    log.add(reading([("Alex Rivera", false)]), context: Self.good, observationMs: 4)
    #expect(
      log.log.roster.names.filter { $0 == "Alex Rivera" }.count == 2,
      "two people sharing a name stay two")
    #expect(log.log.roster.selfNames == ["Sam"])
  }

  @Test("a name a reader proved two people share is never nameable, even after a single view")
  func sharedNamesStay() {
    var log = CallSpeakerAccumulator(surface: .meet, rules: nil, lag: nil)
    log.add(reading([("Alex Rivera", true)]), context: Self.good, observationMs: 1)
    let proof = CallSpeakerReading(
      speaking: [], roster: CallSpeakerRoster(names: ["Alex Rivera"], selfNames: []),
      rosterFromParticipantList: false,
      participants: [
        CallParticipant(key: "0", name: "Alex Rivera", isTalking: false, isSelf: false)
      ],
      participantIdentityEstablished: true, sharedNames: ["Alex Rivera"])
    log.add(proof, context: Self.good, observationMs: 2)
    log.add(reading([("Alex Rivera", true)]), context: Self.good, observationMs: 3)
    #expect(log.log.roster.names.filter { $0 == "Alex Rivera" }.count == 2)
    #expect(MeetingSpeakerNamer.uniqueRosterNames(log.log.roster).isEmpty)
  }

  // MARK: - Presence and health (13B)

  /// A complete participant list showing `names`, nobody talking.
  private func list(_ names: [String], complete: Bool = true) -> CallSpeakerReading {
    CallSpeakerReading(
      speaking: [], roster: CallSpeakerRoster(names: names, selfNames: []),
      rosterFromParticipantList: complete,
      participants: names.enumerated().map {
        CallParticipant(key: "\($0.offset)", name: $0.element, isTalking: false, isSelf: false)
      },
      participantIdentityEstablished: true, sharedNames: [], participantListComplete: complete)
  }

  private func presence(_ log: CallSpeakerAccumulator, _ name: String) -> CallNamePresence? {
    log.log.segments.first?.presence?.first { $0.name == name }
  }

  @Test("a late joiner's first sighting is when the list first showed them")
  func lateJoin() {
    var log = CallSpeakerAccumulator(surface: .teamsApp, rules: nil, lag: nil)
    log.add(list(["Alex Rivera"]), context: Self.good, observationMs: 1_000)
    log.add(list(["Alex Rivera", "Priya Shah"]), context: Self.good, observationMs: 4_000)
    log.add(list(["Alex Rivera", "Priya Shah"]), context: Self.good, observationMs: 4_500)
    #expect(
      presence(log, "Priya Shah")?.sightings == [
        .init(firstSeenMs: 4_000, lastSeenMs: 4_500, absenceConfirmed: false)
      ])
    #expect(presence(log, "Alex Rivera")?.sightings.first?.firstSeenMs == 1_000)
  }

  @Test("one or two missing lists never close a sighting; three over a second do; return reopens")
  func leaveAndReturn() {
    var log = CallSpeakerAccumulator(surface: .teamsApp, rules: nil, lag: nil)
    log.add(list(["Alex Rivera", "Priya Shah"]), context: Self.good, observationMs: 1_000)
    log.add(list(["Alex Rivera"]), context: Self.good, observationMs: 1_500)
    log.add(list(["Alex Rivera", "Priya Shah"]), context: Self.good, observationMs: 2_000)
    #expect(
      presence(log, "Priya Shah")?.absences.isEmpty == true, "one missing list is not a leave")
    for ms in [2_500, 3_000] {
      log.add(list(["Alex Rivera"]), context: Self.good, observationMs: ms)
    }
    #expect(presence(log, "Priya Shah")?.absences.isEmpty == true, "two lists over 500 ms")
    log.add(list(["Alex Rivera"]), context: Self.good, observationMs: 3_500)
    let gone = presence(log, "Priya Shah")
    #expect(gone?.absences == [.init(firstMissingMs: 2_500, confirmedAtMs: 3_500)])
    #expect(
      gone?.sightings == [.init(firstSeenMs: 1_000, lastSeenMs: 2_000, absenceConfirmed: true)])
    #expect(gone?.isConfirmedAbsent(at: 3_000) == true)
    log.add(list(["Alex Rivera", "Priya Shah"]), context: Self.good, observationMs: 9_000)
    let back = presence(log, "Priya Shah")
    #expect(back?.sightings.count == 2)
    #expect(
      back?.sightings.last == .init(firstSeenMs: 9_000, lastSeenMs: 9_000, absenceConfirmed: false))
    #expect(back?.isConfirmedAbsent(at: 8_999) == true)
    #expect(back?.isConfirmedAbsent(at: 9_000) == false)
    #expect(back?.isConfirmedAbsent(at: 500) == false, "before the first sighting is not absence")
  }

  @Test(
    "tiles only, a partial list, a gap, an unreadable copy or a dictation pause never prove a leave"
  )
  func noLeaveWithoutCompleteLists() {
    // Tiles only: never.
    var tiles = CallSpeakerAccumulator(surface: .meet, rules: nil, lag: nil)
    tiles.add(
      list(["Alex Rivera", "Priya Shah"], complete: false), context: Self.good, observationMs: 0)
    for ms in stride(from: 500, through: 5_000, by: 500) {
      tiles.add(list(["Alex Rivera"], complete: false), context: Self.good, observationMs: ms)
    }
    #expect(presence(tiles, "Priya Shah")?.absences.isEmpty == true)

    // Each break restarts the run of three.
    func run(_ interrupt: (inout CallSpeakerAccumulator) -> Void) -> CallSpeakerAccumulator {
      var log = CallSpeakerAccumulator(surface: .teamsApp, rules: nil, lag: nil)
      log.add(list(["Alex Rivera", "Priya Shah"]), context: Self.good, observationMs: 0)
      log.add(list(["Alex Rivera"]), context: Self.good, observationMs: 500)
      log.add(list(["Alex Rivera"]), context: Self.good, observationMs: 1_000)
      interrupt(&log)
      log.add(list(["Alex Rivera"]), context: Self.good, observationMs: 1_500)
      return log
    }
    let unreadable = run {
      $0.add(
        nil, context: CallCaptureContext(completeness: .unreadable, scope: .resolved),
        observationMs: 1_200)
    }
    #expect(presence(unreadable, "Priya Shah")?.absences.isEmpty == true)
    let dictation = run { $0.noteDictationSkip() }
    #expect(presence(dictation, "Priya Shah")?.absences.isEmpty == true)
    let stale = run { $0.noteStaleDrop() }
    #expect(presence(stale, "Priya Shah")?.absences.isEmpty == true)
    let partial = run {
      $0.add(list(["Alex Rivera"], complete: false), context: Self.good, observationMs: 1_200)
    }
    #expect(presence(partial, "Priya Shah")?.absences.isEmpty == true)
    let control = run { _ in }
    #expect(
      presence(control, "Priya Shah")?.absences.count == 1, "without a break the run confirms")

    // A list read more than 1.5 s after the one before starts a new run.
    var gap = CallSpeakerAccumulator(surface: .teamsApp, rules: nil, lag: nil)
    gap.add(list(["Alex Rivera", "Priya Shah"]), context: Self.good, observationMs: 0)
    for ms in [500, 1_000, 3_000] {
      gap.add(list(["Alex Rivera"]), context: Self.good, observationMs: ms)
    }
    #expect(presence(gap, "Priya Shah")?.absences.isEmpty == true)
  }

  @Test("an interruption between lists restarts the run")
  func interruptionBreaksRun() {
    var log = CallSpeakerAccumulator(surface: .teamsApp, rules: nil, lag: nil)
    log.add(list(["Alex Rivera", "Priya Shah"]), context: Self.good, observationMs: 0)
    log.add(list(["Alex Rivera"]), context: Self.good, observationMs: 500)
    log.add(list(["Alex Rivera"]), context: Self.good, observationMs: 1_000)
    log.noteInterruption()
    log.add(list(["Alex Rivera"]), context: Self.good, observationMs: 1_500)
    #expect(presence(log, "Priya Shah")?.absences.isEmpty == true)
  }

  @Test("a name seen again after its sightings are full is no longer treated as gone")
  func sightingsFull() throws {
    var log = CallSpeakerAccumulator(surface: .teamsApp, rules: nil, lag: nil)
    var ms = 0
    for _ in 0..<CallNamePresence.maximumSightings {
      log.add(list(["Alex Rivera", "Priya Shah"]), context: Self.good, observationMs: ms)
      for _ in 0..<3 {
        ms += 500
        log.add(list(["Alex Rivera"]), context: Self.good, observationMs: ms)
      }
      ms += 500
    }
    #expect(presence(log, "Priya Shah")?.sightings.count == CallNamePresence.maximumSightings)
    let last = ms
    log.add(list(["Alex Rivera", "Priya Shah"]), context: Self.good, observationMs: last)
    let saved = try #require(presence(log, "Priya Shah"))
    #expect(saved.sightingsFull == true)
    #expect(!saved.isConfirmedAbsent(at: last + 1_000), "seen again: not known to be gone")
    let back = try JSONDecoder().decode(
      CallSpeakerLog.self, from: JSONEncoder().encode(log.log))
    #expect(back.segments.first?.presence?.first { $0.name == "Priya Shah" }?.sightingsFull == true)
  }

  @Test("health counts every capture, admission and skipped tick, with no names")
  func healthCounts() {
    var log = CallSpeakerAccumulator(surface: .meet, rules: nil, lag: nil)
    log.add(reading([("Alex Rivera", true)]), context: Self.good, observationMs: 1)
    log.add(reading([("Alex Rivera", false)]), context: Self.good, observationMs: 2)
    log.add(
      reading([("Alex Rivera", true), ("Alex Rivera", false)]), context: Self.good,
      observationMs: 3)
    log.add(
      nil, context: CallCaptureContext(completeness: .truncated, scope: .resolved), observationMs: 4
    )
    log.add(
      nil, context: CallCaptureContext(completeness: .complete, scope: .unresolved),
      observationMs: 5)
    log.noteBusySkip()
    log.noteDictationSkip()
    log.noteNoPermission()
    log.noteStaleDrop()
    log.noteWalk(durationUs: 300, nodes: 40)
    log.noteWalk(durationUs: 100, nodes: 90)
    let health = log.log.segments.first?.health
    #expect(health?.captureAttempts == 5)
    #expect(health?.completeCaptures == 4)
    #expect(health?.truncatedCaptures == 1)
    #expect(health?.unresolvedScopeCaptures == 1)
    #expect(health?.admittedSpeakingObservations == 1)
    #expect(health?.admittedQuietObservations == 1)
    #expect(health?.withheldByReason == ["ambiguousTalker": 1])
    #expect(health?.skippedBusyTicks == 1)
    #expect(health?.skippedDictationTicks == 1)
    #expect(health?.missingPermissionTicks == 1)
    #expect(health?.staleResultDrops == 1)
    #expect(health?.walkDurationCount == 2)
    #expect(health?.walkDurationTotalUs == 400)
    #expect(health?.walkDurationMaxUs == 300)
    #expect(health?.nodesVisitedTotal == 130)
    #expect(health?.nodesVisitedMax == 90)
    #expect(log.log.presencePolicy == .current)
  }

  @Test("status: unreadable copies only, then observed; no permission only before any use")
  func status() {
    var log = CallSpeakerAccumulator(surface: .meet, rules: nil, lag: nil)
    log.add(
      nil, context: CallCaptureContext(completeness: .unreadable, scope: .resolved),
      observationMs: 1)
    #expect(log.status == .unreadable)
    log.noteNoPermission()
    #expect(log.status == .noPermission)
    log.add(reading([("Alex Rivera", false)]), context: Self.good, observationMs: 2)
    #expect(log.status == .observed)
    log.noteNoPermission()
    #expect(log.status == .observed, "earlier evidence is not erased")
  }

  @Test("Teams app: the compact view and its main window are one meeting; two meetings are not")
  func teamsAppScope() {
    func window(_ title: String?, _ label: String) -> CallAXWindow {
      CallAXWindow(
        title: title,
        root: CallAXNode(
          role: "AXWindow", children: [CallAXNode(role: "AXGroup", description: label)]))
    }
    func scope(_ windows: [CallAXWindow]) -> CallCaptureContext.Scope {
      CallSpeakerSurfaceReader.scope(
        surface: .teamsApp,
        capture: CallAXCapture(
          windows: windows, documents: [], completeness: .complete, readStartHostTime: 0,
          readEndHostTime: 0),
        family: .teams, zoomLabels: .builtIn)
    }
    let compact = window(
      "Meeting compact view | Meeting with Saurabh Vaish", "Alex Rivera (Guest) is speaking")
    let main = window("Meeting with Saurabh Vaish", "Priya Shah is speaking")
    let other = window("Weekly sync", "Sam Lee is speaking")
    let chat = window("Chat | Microsoft Teams", "nothing a reader reads")
    #expect(scope([compact, main, chat]) == .resolved)
    #expect(scope([compact, other]) == .unresolved, "a held call and the current one")
    #expect(scope([window(nil, "Alex Rivera is speaking")]) == .unresolved)
  }

  @Test("Zoom app: exactly one meeting window, and no meeting content anywhere else")
  func zoomAppScope() {
    func meeting() -> CallAXWindow {
      CallAXWindow(
        title: "Zoom Meeting",
        root: CallAXNode(role: "AXWindow", identifier: "zm.meeting.window.main"))
    }
    func scope(_ windows: [CallAXWindow]) -> CallCaptureContext.Scope {
      CallSpeakerSurfaceReader.scope(
        surface: .zoomApp,
        capture: CallAXCapture(
          windows: windows, documents: [], completeness: .complete, readStartHostTime: 0,
          readEndHostTime: 0),
        family: .zoom, zoomLabels: .builtIn)
    }
    let panel = CallAXWindow(
      title: "Participants (2)",
      root: CallAXNode(
        role: "AXWindow",
        children: [
          CallAXNode(
            role: "AXTabGroup",
            description: "Alex Rivera, Computer audio unmuted, Video off, active speaker")
        ]))
    let home = CallAXWindow(title: "Zoom Workplace", root: CallAXNode(role: "AXWindow"))
    #expect(scope([meeting(), home]) == .resolved)
    #expect(scope([meeting(), meeting()]) == .unresolved, "two meeting windows")
    #expect(scope([home]) == .unresolved, "no meeting window")
    // #4013 reading resilience §3.2 (intentional change): the meeting window shows no tile, so
    // the one other window with tiles supplies them instead of withholding the capture.
    #expect(scope([meeting(), panel]) == .resolved, "tiles only in another window")
    #expect(scope([meeting(), panel, panel]) == .unresolved, "a tie for most tiles")
  }

  @Test("the surface comes from the call family and whether a browser held the microphone")
  func surfaceChoice() {
    #expect(CallSpeakerSurfaceChoice.surface(family: .zoom, rule: .callApp(.zoom)) == .zoomApp)
    #expect(CallSpeakerSurfaceChoice.surface(family: .zoom, rule: .browser(.chrome)) == .zoomWeb)
    #expect(CallSpeakerSurfaceChoice.surface(family: .teams, rule: .callApp(.teams)) == .teamsApp)
    #expect(CallSpeakerSurfaceChoice.surface(family: .teams, rule: .browser(.safari)) == .teamsWeb)
    #expect(CallSpeakerSurfaceChoice.surface(family: .googleMeet, rule: .browser(.chrome)) == .meet)
    #expect(
      CallSpeakerSurfaceChoice.surface(family: .googleMeet, rule: .callApp(.googleMeet)) == nil)
    #expect(CallSpeakerSurfaceChoice.source(for: .meet) == .rules)
    #expect(CallSpeakerSurfaceChoice.source(for: .zoomApp) == .app)
  }

  // MARK: - Capacity (#4013 13B.5)

  @Test(
    "a reading that would pass a cap is not kept at all, and collection stops keeping what it had")
  func capacityIsWholeReading() {
    var limits = CallEvidenceLimits.current
    limits.names = 3
    var log = CallSpeakerAccumulator(surface: .meet, rules: nil, lag: nil, limits: limits)
    log.add(
      reading([("Alex Rivera", true), ("Priya Shah", false)]), context: Self.good,
      observationMs: 1_000)
    let kept = log.log
    log.add(
      reading([("Alex Rivera", true), ("Sam", false), ("Dana Okafor", false)]), context: Self.good,
      observationMs: 1_500)
    #expect(log.capacityReached == .names)
    #expect(log.log.roster == kept.roster, "no part of the reading is kept")
    #expect(log.log.observations == kept.observations)
    #expect(log.log.segments.first?.presence == kept.segments.first?.presence)
    log.add(reading([("Alex Rivera", true)]), context: Self.good, observationMs: 2_000)
    #expect(log.log.observations == kept.observations, "stopped for good")
    #expect(log.health.evidenceCapacityDrops == 2)
    #expect(log.log.shapeProblem == nil)
  }

  @Test("each cap stops collection at the reading that would pass it")
  func eachCap() {
    func reached(
      _ set: (inout CallEvidenceLimits) -> Void, baseline: CallEvidenceUsage = .init(),
      _ readings: [CallSpeakerReading]
    ) -> CallEvidenceCapacity? {
      var limits = CallEvidenceLimits.current
      set(&limits)
      var log = CallSpeakerAccumulator(
        surface: .meet, rules: nil, lag: nil, limits: limits, baseline: baseline)
      for (n, reading) in readings.enumerated() {
        log.add(reading, context: Self.good, observationMs: 1_000 + n * 500)
      }
      return log.capacityReached
    }
    let alex = reading([("Alex Rivera", true)])
    let priya = reading([("Priya Shah", true), ("Alex Rivera", false)])
    #expect(reached({ $0.runs = 1 }, [alex, alex]) == nil, "control: one run")
    #expect(reached({ $0.runs = 1 }, [alex, priya]) == .runs)
    #expect(reached({ $0.samples = 2 }, [alex, alex, alex]) == .samples)
    #expect(reached({ $0.speakingReferences = 1 }, [alex, priya]) == .speakingReferences)
    #expect(reached({ $0.rosterReferences = 1 }, [priya]) == .rosterReferences)
    #expect(reached({ $0.presenceEntries = 1 }, [priya]) == .presenceEntries)
    var earlier = CallEvidenceUsage()
    earlier.insertNames(["Dana Okafor", "Sam"])
    #expect(
      reached({ $0.names = 3 }, baseline: earlier, [priya]) == .names,
      "earlier segments count too")
  }

  @Test("a reading with a name too long for the log is not kept and proves no one left")
  func overlongName() {
    var log = CallSpeakerAccumulator(surface: .meet, rules: nil, lag: nil)
    log.add(reading([("Alex Rivera", true)]), context: Self.good, observationMs: 1_000)
    let kept = log.log
    log.add(
      reading([(String(repeating: "x", count: 300), true)]), context: Self.good,
      observationMs: 1_500)
    #expect(log.log.roster == kept.roster)
    #expect(log.log.observations == kept.observations)
    #expect(log.log.segments.first?.presence == kept.segments.first?.presence)
    #expect(log.health.invalidNameReadings == 1)
    #expect(log.capacityReached == nil)
  }

  // MARK: - Zoom app policy (#4013 13B runtime receipt)

  /// The live Zoom app as measured on 2026-10-29: a meeting window with a talking tile, the
  /// "End" and "More meeting controls" buttons whose children fail to read, the participants
  /// list (with a button inside it), and the home window whose banner's identifier fails.
  private static func zoomTree() -> Tree {
    let tree = Tree()
    tree.node(1, "AXWindow", children: [2, 3, 4, 5, 10, 11])
    tree.texts[1] = [.identifier: "zm.meeting.window.main", .title: "Zoom Meeting"]
    tree.node(2, "AXTabGroup")
    tree.texts[2] = [.title: "Alex Rivera, Computer audio unmuted, Video off, active speaker"]
    tree.node(3, "AXButton")
    tree.texts[3] = [.description: "End", .identifier: "leave"]
    tree.node(4, "AXButton")
    tree.texts[4] = [.description: "More meeting controls, collapsed", .identifier: "more"]
    tree.failing = ["3.AXChildren", "4.AXChildren", "21.AXIdentifier"]
    tree.node(5, "AXOutline", children: [30, 31, 8])
    tree.texts[5] = [.description: "Participants list"]
    // Each joined row: its entry and the "More options for" button that binds it (2026-10-29).
    tree.node(30, "AXCell", children: [6, 32])
    tree.texts[30] = [.identifier: "ZMHCTableItemType_PANELIST"]
    tree.node(31, "AXCell", children: [7, 33])
    tree.texts[31] = [.identifier: "ZMHCTableItemType_PANELIST"]
    tree.node(6, "AXStaticText")
    tree.texts[6] = [.value: "Alex Rivera"]
    tree.node(32, "AXMenuButton")
    tree.texts[32] = [.description: "More options for Alex Rivera, collapsed"]
    tree.node(7, "AXStaticText")
    tree.texts[7] = [.value: "Priya Shah"]
    tree.node(33, "AXMenuButton")
    tree.texts[33] = [.description: "More options for Priya Shah, collapsed"]
    tree.node(8, "AXButton", children: [9])
    tree.node(9, "AXImage")
    tree.node(10, "AXStaticText")
    tree.texts[10] = [.value: "Participants (2)"]
    // A plain button wrapping a tile: read whole, so the tile stays visible.
    tree.node(11, "AXButton", children: [12])
    tree.node(12, "AXTabGroup")
    tree.texts[12] = [.title: "Priya Shah, Computer audio muted, Video off"]
    tree.node(20, "AXWindow", children: [21])
    tree.texts[20] = [.title: "Zoom Workplace"]
    tree.node(21, "AXUnknown")
    return tree
  }

  @Test("the Zoom app copy leaves out its home window and toolbar buttons and reads the call")
  func zoomPolicyReadsTheCall() throws {
    let tree = Self.zoomTree()
    let copy = capture(tree, windows: [1, 20], policy: .zoomApp)
    #expect(copy.completeness == .complete)
    #expect(!tree.queried.contains("3.AXChildren"))
    #expect(!tree.queried.contains("4.AXChildren"))
    #expect(!tree.queried.contains("21.AXIdentifier"), "the home window is never walked")
    #expect(tree.queried.contains("8.AXChildren"), "a button inside the list is still read")
    #expect(tree.queried.contains("11.AXChildren"), "a button without a toolbar identifier is read")
    #expect(copy.prunedControls == 2)
    #expect(copy.skippedWindows == 1)
    #expect(copy.failedReads == 0)
    let reading = ZoomAppSpeakerReader.read(windows: copy.windows)
    #expect(reading.participants.compactMap(\.name) == ["Alex Rivera", "Priya Shah"])
    #expect(reading.roster.names == ["Alex Rivera", "Priya Shah"])
    #expect(reading.speaking == ["Alex Rivera"])
    #expect(reading.participantListComplete)
    // Control: read whole, the same app is unreadable.
    let whole = Self.zoomTree()
    #expect(capture(whole, windows: [1, 20]).completeness == .unreadable)
  }

  @Test("under the Zoom policy a failed read the call needs still makes the copy unreadable")
  func zoomPolicyKeepsRealFailures() {
    for (failing, expected) in [
      ("6.AXValue", "AXValue.AXStaticText.tile_or_list"), ("5.AXChildren", "AXChildren.AXOutline.tile_or_list"),
      ("8.AXChildren", "AXChildren.AXButton.tile_or_list"), ("2.AXRole", "AXRole.other.other"),
      ("11.AXChildren", "AXChildren.AXButton.other"), ("2.AXTitle", "AXTitle.AXTabGroup.tile_or_list"),
    ] {
      let tree = Self.zoomTree()
      tree.failing.insert(failing)
      let copy = capture(tree, windows: [1, 20], policy: .zoomApp)
      #expect(copy.completeness == .unreadable)
      #expect(copy.firstZoomReadFailure?.token == expected)
    }
    // A window that only looks like home (it has an identifier) is walked. Its banner's failed
    // identifier is a label no reader uses, so it is tolerated and counted (#4013 reading
    // resilience §3.1); its failed children are not.
    let tree = Self.zoomTree()
    tree.texts[20] = [.title: "Zoom Workplace", .identifier: "zm.other"]
    let walked = capture(tree, windows: [1, 20], policy: .zoomApp)
    #expect(tree.queried.contains("21.AXIdentifier"))
    #expect(walked.completeness == .complete)
    #expect(walked.toleratedFailures == 1)
    #expect(walked.firstZoomReadFailure == nil)
    let broken = Self.zoomTree()
    broken.texts[20] = [.title: "Zoom Workplace", .identifier: "zm.other"]
    broken.failing.insert("21.AXChildren")
    #expect(capture(broken, windows: [1, 20], policy: .zoomApp).completeness == .unreadable)
    // Each failed read counts once.
    let titled = Self.zoomTree()
    titled.failing.insert("1.AXTitle")
    let copy = capture(titled, windows: [1, 20], policy: .zoomApp)
    let failedQueries = titled.queried.intersection(titled.failing).count
    #expect(copy.failedReads == failedQueries)
    #expect(copy.firstZoomReadFailure?.token == "AXTitle.other.window")
    #expect(copy.completeness == .unreadable)
  }

  @Test("Zoom records the first strict failure, including the closing window title")
  func zoomFailureOrigins() {
    let tree = Tree()
    tree.node(1, "AXWindow", children: [2])
    tree.node(2, "AXOutline", children: [3])
    tree.node(3, "synthetic-private-role")
    tree.failing = ["3.AXDescription", "3.AXIdentifier"]
    #expect(capture(tree, policy: .zoomApp).firstZoomReadFailure?.token == "AXDescription.other.tile_or_list")
    #expect(capture(tree, policy: .standard).firstZoomReadFailure == nil)
    tree.node(3, "AXWebArea")
    tree.failing = ["3.AXURL"]
    #expect(capture(tree, policy: .zoomApp).firstZoomReadFailure?.token == "AXURL.AXWebArea.tile_or_list")
    tree.failing = []
    var access = tree.access()
    let read = access.read
    var titles = 0
    access.read = { element, attribute in
      if element == 1, attribute == .title {
        titles += 1
        if titles == 2 { return .failed }
      }
      return read(element, attribute)
    }
    let closing = CallSpeakerCapture.capture(windows: [1], access: access, bounds: .standard,
      policy: .zoomApp, keepPage: { _ in true }, hostTime: mach_absolute_time)
    #expect(closing.firstZoomReadFailure?.token == "AXTitle.AXWindow.window")
  }

  @Test("a trusted native window-list read of a vanished Zoom process reports its fixed category",
    .tags(.realBoundary), .realBoundaryRun, .enabled(if: AXIsProcessTrusted()))
  func vanishedZoomWindowList() throws {
    let absentPID: pid_t = 901247
    try #require(kill(absentPID, 0) == -1 && errno == ESRCH)
    let windows = CallSpeakerCapture.live(pid: absentPID, bounds: .standard, policy: .zoomApp,
      opensWebContent: false, keepPage: { _ in true })
    #expect(windows.firstZoomReadFailure?.token == "AXWindows.AXApplication.other")
  }

  @Test("a health object written before the newer counters reads them as unknown")
  func olderHealthDecodes() throws {
    var object = try #require(
      JSONSerialization.jsonObject(with: JSONEncoder().encode(CallCaptureHealth()))
        as? [String: Any])
    for key in [
      "invalidNameReadings", "evidenceCapacityDrops", "failedReads", "prunedControls",
      "skippedWindows", "toleratedFailures", "skippedPageCaptures",
      "webContentAsks", "webContentOpens",
    ] {
      #expect(object.removeValue(forKey: key) != nil, "\(key)")
    }
    let health = try JSONDecoder().decode(
      CallCaptureHealth.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(health.failedReads == nil)
    #expect(health.invalidNameReadings == nil)
    #expect(CallCaptureHealth().failedReads == 0, "a new one starts at zero")
    #expect(health.toleratedFailures == nil)
    #expect(CallCaptureHealth().toleratedFailures == 0)
    #expect(health.skippedPageCaptures == nil)
    #expect(CallCaptureHealth().skippedPageCaptures == 0)
    #expect(health.webContentAsks == nil && health.webContentOpens == nil)
    var counting = health
    counting.noteWalk(durationUs: 1, nodes: 1, failedReads: 2, toleratedFailures: 1)
    #expect(counting.failedReads == 2)
    #expect(counting.toleratedFailures == 1)
  }

  /// Teams as measured 2026-11-24 (#4436): its page opens to the second read with the flag on.
  private final class Teams {
    let tree = Tree()
    let asks = OSAllocatedUnfairLock(initialState: WebContentAsks())
    var target: CallEvidenceReader.AppRun? = Teams.run()
    var flag: Bool? = false
    var answers = true
    var flagged = 0
    var log: [String] = []
    static let now = ContinuousClock.now

    init() {
      tree.node(1, "AXWindow", children: [2])
      tree.node(2)
      tree.node(3, "AXWebArea")
      tree.texts[3] = [.url: "https://teams.live.com/v2/"]
    }

    static func run(_ pid: Int32 = 7) -> CallEvidenceReader.AppRun {
      .init(pid: pid, bundleIdentifier: "teams", birthSeconds: 1, birthMicroseconds: 0)
    }

    func read(_ copy: () -> CallAXCapture) -> CallAXCapture {
      let flag = AccessibilityWake.ScreenReaderFlag {
        self.log.append("read")
        return self.flag
      } write: { on in
        guard self.answers else { return false }
        self.log.append(on ? "on" : "off")
        self.flag = on
        return true
      }
      return CallSpeakerCapture.openingWebContent(
        copy(), run: { target }, asks: asks, now: Self.now, flag: { _ in flag },
        wait: { _ in flagged < 9 }
      ) {
        flagged += 1
        if flagged == 2 { tree.children[1] = [2, 3] }
        return copy()
      }
    }
  }

  @Test("an asleep Teams opens, its flag put back", arguments: ["whole", "incomplete", "empty"])
  func opensTeamsPage(_ retry: String) {
    let teams = Teams()
    if retry == "incomplete" { teams.tree.failing = ["3.AXChildren"] }
    if retry == "empty" { teams.tree.node(3) }
    #expect(capture(teams.tree).documents.isEmpty, "control: an asleep Teams shows nobody")
    let copy = teams.read { capture(teams.tree) }
    #expect(copy.webContentOpened == (retry != "empty"))
    #expect(copy.completeness == (retry == "incomplete" ? .unreadable : .complete))
    #expect(teams.read { capture(teams.tree) }.webContentOpened == nil)
    #expect(teams.log == ["read", "on", "off"])
  }

  /// A Teams that is open, half read, flagged already or silent, and any other app.
  @Test("left alone", arguments: ["open", "refused", "half", "other app", "on", "unread", "unsent"])
  func leavesAppAlone(_ why: String) {
    let teams = Teams()
    if ["open", "refused"].contains(why) { teams.tree.children[1] = [2, 3] }
    if why == "half" { teams.tree.failing = ["2.AXTitle"] }
    if why == "other app" { teams.target = nil }
    if ["on", "unread"].contains(why) { teams.flag = why == "on" ? true : nil }
    teams.answers = why != "unsent"
    #expect(teams.read { capture(teams.tree) { _ in why != "refused" } }.webContentOpened == nil)
    #expect(teams.log == (["on", "unread", "unsent"].contains(why) ? ["read"] : []))
    #expect(teams.asks.withLock { $0.isDue(Teams.run(), windows: 1, now: Teams.now) })
  }

  @Test("asks are spaced out, restart with a new window, and stop at 40 for one run of the app")
  func boundsAsks() {
    var asks = WebContentAsks()
    var now = ContinuousClock.now
    for wait in [1, 2, 4, 8, 16, 32, 64, 64] {
      asks.spend(Teams.run(), windows: 1, now: now)
      now = now.advanced(by: .seconds(wait))
      let early = now.advanced(by: .milliseconds(-1))
      #expect(!asks.isDue(Teams.run(), windows: 1, now: early), "\(wait)")
      #expect(asks.isDue(Teams.run(), windows: 2, now: early))
      #expect(asks.isDue(Teams.run(), windows: 1, now: now), "\(wait)")
    }
    for count in 9...40 { asks.spend(Teams.run(), windows: count, now: now) }
    #expect(!asks.isDue(Teams.run(), windows: 1, now: now.advanced(by: .seconds(3_600))))
    #expect(asks.isDue(Teams.run(8), windows: 1, now: now), "another run of Teams")
  }

  @Test("only the Zoom app gets the Zoom policy")
  func zoomPolicySelection() {
    #expect(
      CallSpeakerSurfaceChoice.capturePolicy(family: .zoom, rule: .callWindow(.zoom)) == .zoomApp)
    #expect(
      CallSpeakerSurfaceChoice.capturePolicy(family: .zoom, rule: .browser(.chrome)) == .standard)
    #expect(
      CallSpeakerSurfaceChoice.capturePolicy(family: .teams, rule: .callApp(.teams)) == .standard)
  }

  // MARK: - Two-person stretches (#4013 chunk 14)

  /// A reading of a two-person call: the app's count, both people named, the user marked.
  private func pair(
    _ names: [String] = ["Saurabh Vaish", "Alex Rivera"], marked: [String] = ["Saurabh Vaish"],
    count: Int? = 2, identity: Bool = true, shared: Set<String> = [],
    participants: [String?]? = nil, account: [String] = []
  ) -> CallSpeakerReading {
    CallSpeakerReading(
      speaking: [], roster: CallSpeakerRoster(names: names, selfNames: marked),
      rosterFromParticipantList: false,
      participants: (participants ?? names).enumerated().map {
        CallParticipant(key: "\($0.offset)", name: $0.element, isTalking: false, isSelf: false)
      },
      participantIdentityEstablished: identity, sharedNames: shared, participantCount: count,
      accountSelfNames: account)
  }

  @Test("the account name rides with its stretch; a different account starts a new one")
  func pairStretchAccount() {
    var log = CallSpeakerAccumulator(surface: .zoomApp, rules: nil, lag: nil)
    log.add(pair(marked: [], account: [user]), context: Self.good, observationMs: 1_000)
    log.add(pair(marked: [], account: [user]), context: Self.good, observationMs: 2_000)
    log.add(pair(marked: [], account: ["Other Name"]), context: Self.good, observationMs: 3_000)
    // Never a reason to qualify, and an unusable account name is simply not kept.
    log.add(pair(marked: [], account: [""]), context: Self.good, observationMs: 4_000)
    let pairs = log.log.segments[0].pairs ?? []
    #expect(pairs.map(\.accountNames) == [[user], ["Other Name"], []])
    #expect(pairs.map(\.firstMs) == [1_000, 3_000, 4_000])
    #expect(log.log.segments[0].roster.selfNames.isEmpty, "the account is never a mark")
    #expect(CallSpeakerAccumulator.pairEvidence(pair(count: nil, account: [user])) == nil)
  }

  @Test("only a reading the app itself counts as two people, both named, is two-person evidence")
  func pairEvidence() {
    #expect(CallSpeakerAccumulator.pairEvidence(pair())?.names == ["Saurabh Vaish", "Alex Rivera"])
    #expect(CallSpeakerAccumulator.pairEvidence(pair(count: nil)) == nil, "two names alone")
    #expect(CallSpeakerAccumulator.pairEvidence(pair(count: 3)) == nil)
    #expect(CallSpeakerAccumulator.pairEvidence(pair(identity: false)) == nil)
    #expect(CallSpeakerAccumulator.pairEvidence(pair(shared: ["Alex Rivera"])) == nil)
    #expect(
      CallSpeakerAccumulator.pairEvidence(pair(participants: ["Saurabh Vaish", nil])) == nil,
      "an unnamed participant")
    #expect(
      CallSpeakerAccumulator.pairEvidence(pair(participants: ["Saurabh Vaish", "Priya Shah"]))
        == nil, "participants that disagree with the roster")
  }

  @Test("a stretch grows while the same two are read within 7 s, and splits after")
  func pairStretchGrowsAndSplits() {
    var log = CallSpeakerAccumulator(surface: .zoomApp, rules: nil, lag: nil)
    log.add(pair(), context: Self.good, observationMs: 1_000)
    log.add(pair(), context: Self.good, observationMs: 8_000)
    log.add(pair(), context: Self.good, observationMs: 15_001)
    let pairs = log.log.segments[0].pairs ?? []
    #expect(pairs.map(\.firstMs) == [1_000, 15_001])
    #expect(pairs.map(\.lastMs) == [8_000, 15_001])
    #expect(pairs.first?.selfNames == ["Saurabh Vaish"])
  }

  @Test("the same two people listed the other way round continue the same stretch")
  func pairStretchIgnoresOrder() {
    var log = CallSpeakerAccumulator(surface: .zoomApp, rules: nil, lag: nil)
    log.add(
      pair(["Alex Rivera", user], marked: [], account: [user]), context: Self.good,
      observationMs: 1_000)
    log.add(
      pair([user, "Alex Rivera"], marked: [], account: [user]), context: Self.good,
      observationMs: 1_500)
    // A different spelling of one name is a different stretch.
    log.add(
      pair([user, "Alex rivera"], marked: [], account: [user]), context: Self.good,
      observationMs: 2_000)
    let pairs = log.log.segments[0].pairs ?? []
    #expect(pairs.map(\.firstMs) == [1_000, 2_000])
    #expect(pairs.map(\.lastMs) == [1_500, 2_000])
  }

  @Test("another reading or any interruption ends a stretch at its last reading")
  func pairStretchInterruptions() {
    func run(_ interrupt: (inout CallSpeakerAccumulator) -> Void) -> [CallPairStretch] {
      var log = CallSpeakerAccumulator(surface: .zoomApp, rules: nil, lag: nil)
      log.add(pair(), context: Self.good, observationMs: 1_000)
      interrupt(&log)
      log.add(pair(), context: Self.good, observationMs: 1_500)
      return log.log.segments[0].pairs ?? []
    }
    #expect(run { _ in }.count == 1, "control: nothing in between extends it")
    #expect(run { $0.noteDictationSkip() }.count == 2)
    #expect(run { $0.noteBusySkip() }.count == 2)
    #expect(run { $0.noteStaleDrop() }.count == 2)
    #expect(run { $0.noteInterruption() }.count == 2)
    #expect(run { $0.noteNoPermission() }.count == 2)
    #expect(
      run {
        $0.add(
          nil, context: CallCaptureContext(completeness: .truncated, scope: .resolved),
          observationMs: 1_200)
      }.count == 2)
    #expect(
      run { $0.add(self.pair(count: 3), context: Self.good, observationMs: 1_200) }.count == 2)
    #expect(
      run { $0.add(self.pair(marked: []), context: Self.good, observationMs: 1_200) }.count == 3,
      "different marks are a different stretch")
    #expect(run { $0.add(nil, context: Self.good, observationMs: 1_200) }.count == 2, "no reading")
    let tooLong = String(repeating: "x", count: CallSpeakerLog.maximumNameLength + 1)
    #expect(
      run { $0.add(self.pair([self.user, tooLong]), context: Self.good, observationMs: 1_200) }
        .count == 2, "a name no log may hold")
  }

  private let user = "Saurabh Vaish"

  @Test("reaching a cap ends the open stretch at its last kept reading")
  func pairStretchEndsAtCapacity() {
    var limits = CallEvidenceLimits.current
    limits.pairs = 1
    var log = CallSpeakerAccumulator(surface: .zoomApp, rules: nil, lag: nil, limits: limits)
    log.add(pair(), context: Self.good, observationMs: 1_000)
    log.add(pair(), context: Self.good, observationMs: 1_500)
    // A different two people would need a second stretch: the cap stops collection.
    log.add(pair(["Saurabh Vaish", "Priya Shah"]), context: Self.good, observationMs: 2_000)
    #expect(log.capacityReached == .pairs)
    let pairs = log.log.segments[0].pairs ?? []
    #expect(pairs.count == 1)
    #expect(pairs.first?.lastMs == 1_500)
  }
}
