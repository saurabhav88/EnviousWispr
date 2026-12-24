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

  @Test("each item runs its own action with its own apps")
  func itemsRunTheirActions() {
    var ran: [String] = []
    let actions = MeetingSendMenu.Actions(
      setUp: { ran.append("setUp") },
      send: { ran.append("send " + $0.map(\.rawValue).joined(separator: "+")) },
      open: { ran.append("open " + $0.rawValue) },
      update: { ran.append("update " + $0.rawValue) },
      remove: { ran.append("remove " + $0.rawValue) })
    func run(_ items: [HistoryMenuItem]) {
      for item in items {
        switch item.kind {
        case .action(let action): action()
        case .submenu(let children): run(children)
        default: Issue.record("unexpected item \(item.id)")
        }
      }
    }
    let states: [NoteApp: MeetingNoteSender.MenuState] = [
      .obsidian: .sent(canUpdate: true), .notion: .canSend, .appleNotes: .canSend,
    ]
    run(
      MeetingSendMenu.items(
        appsOn: NoteApp.allCases, state: { states[$0] ?? .notSetUp }, actions: actions))
    #expect(
      ran == ["open obsidian", "update obsidian", "remove obsidian", "send notion+appleNotes"])

    // An app that cannot send now is not handed to the pop-up.
    ran = []
    run(
      MeetingSendMenu.items(
        appsOn: [.obsidian, .notion],
        state: { $0 == .notion ? .canSend : .cannotSendNow }, actions: actions))
    run(MeetingSendMenu.items(appsOn: [], state: { _ in .notSetUp }, actions: actions))
    #expect(ran == ["send notion", "setUp"])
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

  @Test("a folder list that failed leaves Send on, so the page can offer the fix")
  func failedListDoesNotBlockSend() {
    let place = NotePlace.obsidian(vaultPath: "/gone", bookmark: nil, folder: "Meetings")
    let failed = MeetingSendPopover.FolderList(.failure(.vaultMissing))
    #expect(failed == .failed)
    #expect(MeetingSendPopover.FolderList(.success([place])) == .found([place]))
    #expect(MeetingSendPopover.canSend(place: place, list: failed, working: false))
    #expect(!MeetingSendPopover.canSend(place: place, list: failed, working: true))
  }

  @Test("Send waits for the folder list, and a folder that was there is not listed twice")
  func sendWaitsForTheList() {
    let place = { (folder: String) in
      NotePlace.obsidian(vaultPath: "/tmp/Work", bookmark: nil, folder: folder)
    }
    let meetings = place("Meetings")
    #expect(!MeetingSendPopover.canSend(place: meetings, list: .loading, working: false))
    #expect(MeetingSendPopover.canSend(place: meetings, list: .found([]), working: false))
    #expect(!MeetingSendPopover.canSend(place: meetings, list: .found([]), working: true))
    #expect(!MeetingSendPopover.canSend(place: nil, list: .found([]), working: false))

    let list = [place(""), place("Meetings")]
    #expect(MeetingSendPopover.adding(place("Meetings"), to: list) == list)
    #expect(MeetingSendPopover.adding(place("Calls"), to: list) == list + [place("Calls")])
  }
}
