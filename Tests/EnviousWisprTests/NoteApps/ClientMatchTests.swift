import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprNoteApps

/// When this fails, the user is offered the wrong client's folder for a meeting.
@Suite(.tags(.productOutcome))
struct ClientMatchTests {
  typealias Invitee = ClientMatch.Invitee

  private static let acme = NoteAppsSetup.ClientRule(
    id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, name: "Acme Inc",
    domains: ["acme.com"],
    place: .obsidian(vaultPath: "/v", bookmark: nil, folder: "Clients/Acme"))
  private static let me = Invitee(name: "Me", address: "me@ourco.com", isSelf: true)

  private static func invitee(_ address: String?, declined: Bool = false) -> Invitee {
    Invitee(name: nil, address: address, declined: declined)
  }

  struct Row: Sendable, CustomTestStringConvertible {
    let name: String
    var shown = "Sync"
    var event: String? = nil
    var calendar = true
    var invitees: [Invitee] = []
    var own: Set<String> = ["ourco.com"]
    var rules: [NoteAppsSetup.ClientRule] = []
    let expected: ClientMatch.Suggestion
    var testDescription: String { name }
  }

  static let rows: [Row] = [
    Row(name: "shown title", shown: "Interview with Jo", expected: .interview),
    Row(
      name: "event title, calendar off", event: "INTERVIEW: Jo", calendar: false,
      expected: .interview),
    Row(name: "German", shown: "Vorstellungsgespräch Jo", expected: .interview),
    Row(
      name: "German application", shown: "Bewerbungsgespräch Jo",
      expected: .interview),
    Row(name: "French", shown: "Entretien Jo", expected: .interview),
    Row(name: "Spanish", shown: "Entrevista-Jo", expected: .interview),
    Row(name: "not the whole word", shown: "Interviewer training", expected: .meetings),
    Row(
      name: "new client", invitees: [me, invitee("dana@acme.com")],
      expected: .client(.new(name: "Acme", domain: "acme.com"))),
    Row(
      name: "co.uk", invitees: [me, invitee("dana@acme.co.uk")],
      expected: .client(.new(name: "Acme", domain: "acme.co.uk"))),
    Row(
      name: "sub-domain is its own domain", invitees: [me, invitee("dana@eu.acme.com")],
      rules: [acme], expected: .client(.new(name: "Acme", domain: "eu.acme.com"))),
    Row(
      name: "existing rule, any case", invitees: [me, invitee("Dana@ACME.com")],
      rules: [acme], expected: .client(.existing(acme))),
    Row(
      name: "calendar off", calendar: false, invitees: [me, invitee("dana@acme.com")],
      rules: [acme], expected: .meetings),
    Row(
      name: "no own domain known", invitees: [invitee("dana@acme.com")], own: [],
      rules: [acme], expected: .meetings),
    Row(
      name: "two outside domains",
      invitees: [me, invitee("dana@acme.com"), invitee("kim@other.com")], rules: [acme],
      expected: .meetings),
    Row(
      name: "other company declined",
      invitees: [me, invitee("dana@acme.com"), invitee("kim@other.com", declined: true)],
      rules: [acme], expected: .client(.existing(acme))),
    Row(
      name: "personal mail and own domain are not outside",
      invitees: [me, invitee("kim@ourco.com"), invitee("dana@gmail.com")],
      expected: .meetings),
  ]

  @Test(arguments: rows)
  func suggestion(_ row: Row) {
    let input = ClientMatch.Input(
      shownTitle: row.shown, eventTitle: row.event, calendarUsable: row.calendar,
      invitees: row.invitees, ownDomains: row.own, rules: row.rules)
    #expect(ClientMatch.suggestion(input) == row.expected)
  }

  @Test func eachSuggestionHasItsReason() {
    #expect(ClientMatch.Suggestion.interview.reason == .titleSaysInterview)
    #expect(ClientMatch.Suggestion.client(.existing(Self.acme)).reason == .fromCalendar)
    #expect(ClientMatch.Suggestion.meetings.reason == .unknownClient)
  }

  private static func vault(_ folder: String) -> NotePlace {
    .obsidian(vaultPath: "/v", bookmark: nil, folder: folder)
  }

  private static func page(_ id: String) -> NotePlace { .notion(pageID: id, name: "Acme") }

  private static func notes(_ account: String) -> NotePlace {
    .appleNotes(accountID: account, folderID: "in \(account)", name: "Acme", account: account)
  }

  struct FolderRow: Sendable, CustomTestStringConvertible {
    let name: String
    let places: [NotePlace]
    var meetings = vault("Meetings")
    let expected: ClientMatch.FolderChoice
    var testDescription: String { name }
  }

  static let folderRows: [FolderRow] = [
    FolderRow(
      name: "three levels, any case", places: [vault("Work/Clients/ACME")],
      expected: .existing(vault("Work/Clients/ACME"))),
    FolderRow(
      name: "four levels", places: [vault("a/b/c/Acme")], expected: .new(name: "Acme")),
    FolderRow(
      name: "only part of the name", places: [vault("Acme Old"), vault("")],
      expected: .new(name: "Acme")),
    FolderRow(
      name: "two of them", places: [vault("Clients/acme"), vault("Acme")],
      expected: .new(name: "Acme")),
    FolderRow(
      name: "Notion page title", places: [.notion(pageID: "p", name: "acme")],
      expected: .existing(.notion(pageID: "p", name: "acme"))),
    FolderRow(
      name: "two Notion pages: the nearest one", places: [page("p1"), page("p2")],
      meetings: page("m"), expected: .existing(page("p1"))),
    FolderRow(
      name: "Notes, two accounts: the one that Meetings is in", places: [notes("a"), notes("b")],
      meetings: notes("b"), expected: .existing(notes("b"))),
    FolderRow(
      name: "Notes, two other accounts", places: [notes("a"), notes("b")], meetings: notes("c"),
      expected: .new(name: "Acme")),
    FolderRow(
      name: "Notes, only in another account", places: [notes("a")], meetings: notes("b"),
      expected: .existing(notes("a"))),
  ]

  @Test(arguments: folderRows)
  func folder(_ row: FolderRow) {
    #expect(
      ClientMatch.folder(forClient: "Acme", in: row.places, beside: row.meetings) == row.expected)
  }
}
