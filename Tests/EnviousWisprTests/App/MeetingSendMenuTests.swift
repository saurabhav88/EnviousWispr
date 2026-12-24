import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore

/// #5652: when these fail, the More menu offers a second send of a note that is there, loses one
/// of today's items, or the pop-up stays open over another meeting.
@MainActor
@Suite("Meeting page send menu (#5652)", .tags(.productOutcome))
struct MeetingSendMenuTests {
  struct Row: CustomTestStringConvertible {
    let name: String
    let appsOn: [NoteApp]
    let states: [NoteApp: MeetingNoteSender.MenuState]
    /// "title" or "title (off)"; a submenu adds its children in brackets.
    let items: [String]
    var testDescription: String { name }
  }

  nonisolated static let table: [Row] = [
    Row(name: "no app set up", appsOn: [], states: [:], items: ["Send to a notes app…"]),
    Row(
      name: "one app", appsOn: [.obsidian], states: [.obsidian: .canSend],
      items: ["Send to Obsidian…"]),
    Row(
      name: "two apps", appsOn: [.obsidian, .notion],
      states: [.obsidian: .canSend, .notion: .canSend], items: ["Send to notes app…"]),
    Row(
      name: "nothing to send", appsOn: [.obsidian], states: [.obsidian: .cannotSendNow],
      items: ["Send to Obsidian… (off)"]),
    Row(
      name: "sending", appsOn: [.obsidian], states: [.obsidian: .sending],
      items: ["Sending to Obsidian… (off)"]),
    Row(
      name: "sent, another app keeps Send", appsOn: [.obsidian, .notion],
      states: [.obsidian: .sent(canUpdate: true), .notion: .canSend],
      items: ["In Obsidian [Open, Update, Remove from Obsidian…]", "Send to Notion…"]),
    Row(
      name: "sent, app since turned off", appsOn: [],
      states: [.obsidian: .sent(canUpdate: false)],
      items: ["In Obsidian [Open, Remove from Obsidian…]"]),
    Row(
      name: "record from a newer build", appsOn: [.obsidian], states: [.obsidian: .readOnly],
      items: ["Update EnviousWispr (off)"]),
  ]

  private static func items(_ row: Row) -> [HistoryMenuItem] {
    MeetingSendMenu.items(
      appsOn: row.appsOn, state: { row.states[$0] ?? .notSetUp },
      actions: .init(setUp: {}, send: { _ in }, open: { _ in }, update: { _ in }, remove: { _ in }))
  }

  private static func describe(_ item: HistoryMenuItem) -> String {
    var text = item.title
    if case .submenu(let children) = item.kind {
      text += " [" + children.map(\.title).joined(separator: ", ") + "]"
    }
    return item.isEnabled ? text : text + " (off)"
  }

  @Test("each state shows the menu lines of the plan", arguments: table)
  func menu(_ row: Row) {
    #expect(Self.items(row).map(Self.describe) == row.items)
  }

  @Test("send comes first, then a divider, then today's items as they were")
  func todaysItemsStay() {
    let today: [HistoryMenuItem] = [
      .init(id: "paste", title: "Paste", kind: .action {}), .divider("d1"),
      .init(id: "delete", title: "Delete", isEnabled: false, kind: .action {}),
    ]
    let menu = MeetingSendMenu.menu(Self.items(Self.table[1]), before: today)
    #expect(menu.map(\.id) == ["send", "send-divider", "paste", "d1", "delete"])
    #expect(menu.map(\.isEnabled) == [true, true, true, true, false])
    #expect(MeetingSendMenu.menu([], before: today).map(\.id) == ["paste", "d1", "delete"])
  }

  @Test("a page change or a deleted meeting closes the pop-up")
  func popUpCloses() {
    let meeting = UUID()
    let popUp = MeetingSendPopUp(meetingID: meeting, mode: .send([.obsidian]))
    #expect(popUp.isShown(on: meeting, meetingExists: true))
    #expect(!popUp.isShown(on: UUID(), meetingExists: true))
    #expect(!popUp.isShown(on: meeting, meetingExists: false))
  }

  @Test("a folder that is not there yet is told apart, and the vault itself is named")
  func newFolder() {
    let place = { (folder: String) in
      NotePlace.obsidian(vaultPath: "/tmp/Work", bookmark: nil, folder: folder)
    }
    #expect(MeetingSendPopover.isNew(place("Meetings"), among: [place("")]))
    #expect(!MeetingSendPopover.isNew(place("meetings"), among: [place("Meetings")]))
    #expect(!MeetingSendPopover.isNew(place(""), among: []))
    #expect(MeetingSendPopover.name(of: place("")) == "Work")
  }
}
