import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore

/// #5652: when this fails, the line above the Meetings list says something that is not true, or
/// its buttons do something else than they say.
@MainActor
@Suite("Line about notes that were not sent (#5652)", .tags(.productOutcome))
struct MeetingNoteFailureLineTests {

  private static func failure(
    _ app: NoteApp = .obsidian, at seconds: TimeInterval = 1, unconfirmed: Bool = false,
    meeting: UUID = UUID()
  ) -> MeetingNoteFailure {
    MeetingNoteFailure(
      meetingID: meeting, app: app, at: Date(timeIntervalSince1970: seconds),
      couldNotConfirm: unconfirmed)
  }

  struct Words: CustomTestStringConvertible {
    let testDescription: String
    let apps: [NoteApp]
    let unconfirmed: [NoteApp]
    let count: Int
    let key: String
    let text: String
  }

  nonisolated static let words: [Words] = [
    Words(
      testDescription: "one note", apps: [.obsidian], unconfirmed: [], count: 1,
      key: "1 note was not sent to %@.", text: "1 note was not sent to Obsidian."),
    Words(
      testDescription: "one unconfirmed note", apps: [], unconfirmed: [.notion], count: 1,
      key: "We could not confirm 1 note in %@.", text: "We could not confirm 1 note in Notion."),
    Words(
      testDescription: "one app", apps: [.obsidian, .obsidian, .obsidian], unconfirmed: [],
      count: 3, key: "%lld notes were not sent to %@.",
      text: "3 notes were not sent to Obsidian."),
    Words(
      testDescription: "two apps", apps: [.obsidian, .obsidian, .notion], unconfirmed: [],
      count: 3, key: "%lld notes were not sent.", text: "3 notes were not sent."),
    Words(
      testDescription: "only unconfirmed", apps: [],
      unconfirmed: [.obsidian, .obsidian, .obsidian],
      count: 3, key: "We could not confirm %lld notes in %@.",
      text: "We could not confirm 3 notes in Obsidian."),
    Words(
      testDescription: "unconfirmed in two apps", apps: [],
      unconfirmed: [.obsidian, .notion, .notion], count: 3,
      key: "We could not confirm %lld notes.", text: "We could not confirm 3 notes."),
    Words(
      testDescription: "mixed", apps: [.obsidian, .obsidian], unconfirmed: [.notion], count: 2,
      key: "%lld notes were not sent to %@.", text: "2 notes were not sent to Obsidian."),
  ]

  @Test("the line counts and names what is true", arguments: words)
  func says(_ row: Words) throws {
    let failures =
      row.apps.map { Self.failure($0) }
      + row.unconfirmed.map { Self.failure($0, unconfirmed: true) }
    let summary = try #require(MeetingNoteFailureSummary(failures, closedAt: nil))
    #expect(summary.count == row.count)
    #expect(summary.text.key == row.key)
    #expect(MeetingNoteFailureLine.content(for: summary).text == row.text)
  }

  @Test("no failure, or none newer than the last Close, draws nothing")
  func nothing() {
    #expect(MeetingNoteFailureSummary([], closedAt: nil) == nil)
    let old = [Self.failure(at: 5)]
    #expect(MeetingNoteFailureSummary(old, closedAt: Date(timeIntervalSince1970: 5)) == nil)
    let newer = old + [Self.failure(at: 6)]
    #expect(
      MeetingNoteFailureSummary(newer, closedAt: Date(timeIntervalSince1970: 5))?.count == 1)
  }

  @Test("Show opens the newest meeting, and the X closes and has a name")
  func buttons() throws {
    let newest = UUID()
    let summary = try #require(
      MeetingNoteFailureSummary(
        [Self.failure(at: 1), Self.failure(at: 3, meeting: newest), Self.failure(at: 2)],
        closedAt: nil))
    let buttons = MeetingNoteFailureLine.content(for: summary).buttons
    #expect(buttons.map(\.label) == ["Show", "Close"])
    #expect(buttons.last?.style == .close)

    var opened: [UUID] = []
    var closed = 0
    for button in buttons {
      MeetingNoteFailureLine.perform(
        button.action, summary: summary, open: { opened.append($0) }, close: { closed += 1 })
    }
    #expect(opened == [newest])
    #expect(closed == 1)
  }
}
