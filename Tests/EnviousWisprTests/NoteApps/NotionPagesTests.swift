import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprNoteApps

/// When these fail, the user cannot find the page for the notes, or a page is offered that is not
/// there.
@Suite("Choosing a Notion page (#5652)", .tags(.productOutcome))
struct NotionPagesTests {
  private static func entry(_ number: Int, _ title: String, type: String = "page") -> String {
    let hex = FakeNotion.id(number).filter { $0 != "-" }
    return #"{"type":"\#(type)","url":"https://app.notion.com/p/\#(hex)?pvs=204","#
      + #""title":"\#(title)"}"#
  }

  private static func list(_ entries: String...) -> String {
    #"{"results":[\#(entries.joined(separator: ","))]}"#
  }

  private static func choice(_ number: Int, _ title: String) -> NotionPageChoice {
    NotionPageChoice(id: FakeNotion.id(number), title: title)
  }

  private func rig() async throws -> NotionRig {
    let rig = try await NotionRig()
    let lists = [
      "recent": Self.list(Self.entry(1, "Clients"), Self.entry(9, "Tasks", type: "database")),
      "private": Self.list(Self.entry(2, ""), Self.entry(1, "Clients")),
      "shared": Self.list(Self.entry(3, "Team home")),
      "favorites": Self.list(Self.entry(3, "Team home"), Self.entry(4, "Notes")),
    ]
    rig.notion.change { $0.pageLists = lists }
    return rig
  }

  @Test("the four lists in order, without databases and without a page twice")
  func firstList() async throws {
    let rig = try await rig()
    #expect(
      await rig.destination.pages(matching: nil)
        == .success([
          Self.choice(1, "Clients"), Self.choice(2, ""), Self.choice(3, "Team home"),
          Self.choice(4, "Notes"),
        ]))
    #expect(
      rig.notion.arguments
        == ["recent", "private", "shared", "favorites"].map { #"{"limit":50,"source":"\#($0)"}"# })
  }

  @Test("one list that fails does not hide the others, and all fail gives the first failure")
  func failedLists() async throws {
    let one = try await rig()
    one.notion.fail("notion-list-pages", .status(403))
    #expect(
      await one.destination.pages(matching: " ")
        == .success([
          Self.choice(2, ""), Self.choice(1, "Clients"), Self.choice(3, "Team home"),
          Self.choice(4, "Notes"),
        ]))

    let all = try await rig()
    let offline = FakeNotion.Fault.lost(.notConnectedToInternet)
    all.notion.fail("notion-list-pages", .status(403), offline, offline, offline)
    #expect(await all.destination.pages(matching: nil) == .failure(.blockedByAdmin))
  }

  @Test("a search sends the words, asks for no text, and gives the pages")
  func search() async throws {
    let rig = try await rig()
    let reply = Self.list(Self.entry(5, "Acme"), Self.entry(6, "Acme list", type: "database"))
    rig.notion.change { $0.pageLists["search"] = reply }
    #expect(
      await rig.destination.pages(matching: " acme ") == .success([Self.choice(5, "Acme")]))
    #expect(rig.notion.toolCalls == ["notion-search"])
    #expect(rig.notion.arguments == [#"{"max_highlight_length":0,"page_size":25,"query":"acme"}"#])
  }

  @Test(
    "a search reply of an unknown shape means that Notion changed",
    arguments: [#"{"hits":[]}"#, #"{"results":[{"name":"Acme"}]}"#, #"{"results":["Acme"]}"#])
  func unknownShape(reply: String) async throws {
    let rig = try await rig()
    rig.notion.change { $0.pageLists["search"] = reply }
    #expect(await rig.destination.pages(matching: "acme") == .failure(.appChanged))
  }

  @Test("without the list tool there is no list, and a page is still made")
  func noListTool() async throws {
    let rig = try await rig()
    rig.notion.add(1, "Clients")
    rig.notion.change { $0.tools.removeAll { $0 == "notion-list-pages" } }
    #expect(await rig.destination.pages(matching: nil) == .failure(.appChanged))
    let made = await rig.destination.makeRoot(named: "Meetings", under: Self.choice(1, "Clients"))
    #expect(
      made == .success(.notion(pageID: FakeNotion.id(1_001), name: "Meetings", workspaceID: "w")))
  }

  @Test("the page for the notes is made once, and a page that cannot be written to says so")
  func makeRoot() async throws {
    let rig = try await rig()
    rig.notion.add(1, "Clients")
    let page = Self.choice(1, "Clients")
    rig.notion.fail("notion-create-pages", .toolError(#"{"code":"restricted_resource"}"#))
    #expect(
      await rig.destination.makeRoot(named: "Meetings", under: page) == .failure(.placeReadOnly))
    #expect(rig.notion.children(of: page.id).isEmpty)

    let made = await rig.destination.makeRoot(named: "Meetings", under: page)
    #expect(
      made == .success(.notion(pageID: FakeNotion.id(1_001), name: "Meetings", workspaceID: "w")))
    #expect(await rig.destination.makeRoot(named: "Meetings", under: page) == made)
    #expect(rig.notion.children(of: page.id).map(\.title) == ["Meetings"])
  }

  @Test("a page of that name that the user may only read is not taken")
  func makeRootFindsReadOnly() async throws {
    let rig = try await rig()
    rig.notion.add(1, "Clients")
    rig.notion.add(2, "meetings", "Old text", under: FakeNotion.id(1))
    let page = Self.choice(1, "Clients")
    rig.notion.fail("notion-update-page", .toolError(#"{"code":"restricted_resource"}"#))
    #expect(
      await rig.destination.makeRoot(named: "Meetings", under: page) == .failure(.placeReadOnly))

    #expect(
      await rig.destination.makeRoot(named: "Meetings", under: page)
        == .success(.notion(pageID: FakeNotion.id(2), name: "meetings", workspaceID: "w")))
    let there = try #require(rig.notion.page(FakeNotion.id(2)))
    #expect(there.title == "meetings")
    #expect(there.text == "Old text")
    #expect(!rig.notion.toolCalls.contains("notion-create-pages"))
  }

  @Test(
    "the user is asked to sign in again in the last two weeks",
    arguments: [(165, false), (166, true), (180, true), (181, true)])
  func signInDates(day: Int, asks: Bool) {
    let since = NotionRig.now
    let now = since.addingTimeInterval(Double(day) * 86_400)
    #expect(NotionSession.asksAgainSoon(since: since, now: now) == asks)
    #expect(NotionSession.signInEnds(since: since) == since.addingTimeInterval(15_552_000))
  }
}
