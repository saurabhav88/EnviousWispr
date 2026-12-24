import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprNoteApps

/// When this fails, the user sees a note in their notes app with text missing, in the wrong
/// order, or an "Update" line for a meeting they did not change.
@Suite(.tags(.productOutcome))
struct MeetingNoteBuilderTests {
  private static let headings = NoteHeadings(
    people: "People", invited: "Invited", myNotes: "My notes", transcript: "Transcript")
  private static let date = Date(timeIntervalSince1970: 1_798_027_200)

  private static func source(
    summary: String? = nil, ownNotes: String? = nil, transcript: [MeetingNoteSource.Line] = [],
    speakers: [String] = [], invited: [String] = [], title: String = "Acme",
    date: Date = MeetingNoteBuilderTests.date
  ) -> MeetingNoteSource {
    MeetingNoteSource(
      title: title, date: date, speakers: speakers, invited: invited, summary: summary,
      ownNotes: ownNotes, transcript: transcript)
  }

  private static func note(
    _ source: MeetingNoteSource, _ parts: NoteParts = NoteParts()
  ) -> MeetingNote? {
    MeetingNoteBuilder.note(from: source, parts: parts, headings: headings)
  }

  struct Order: Sendable, CustomTestStringConvertible {
    let name: String
    let summary: String
    let blocks: [MeetingNote.Block]
    var testDescription: String { name }
  }

  static let orders: [Order] = [
    Order(
      name: "both headings once",
      summary: """
        ## Overview
        A call.

        ## Decisions
        - Ship it

        ## Action items
        - Write to Sam

        ## Open questions
        - Price
        """,
      blocks: [
        .heading(level: 2, .markdown("Decisions")),
        .bullet(depth: 0, .markdown("Ship it")),
        .heading(level: 2, .markdown("Action items")),
        .task(depth: 0, done: false, .markdown("Write to Sam")),
        .heading(level: 2, .markdown("Overview")),
        .paragraph(.markdown("A call.")),
        .heading(level: 2, .markdown("Open questions")),
        .bullet(depth: 0, .markdown("Price")),
      ]),
    Order(
      name: "one heading missing",
      summary: "## Overview\nA call.\n## Action items\n- Write to Sam",
      blocks: [
        .heading(level: 2, .markdown("Overview")),
        .paragraph(.markdown("A call.")),
        .heading(level: 2, .markdown("Action items")),
        .task(depth: 0, done: false, .markdown("Write to Sam")),
      ]),
    Order(
      name: "a heading twice",
      summary: "## Overview\n## Decisions\n- A\n## Action items\n- B\n## Decisions\n- C",
      blocks: [
        .heading(level: 2, .markdown("Overview")),
        .heading(level: 2, .markdown("Decisions")),
        .bullet(depth: 0, .markdown("A")),
        .heading(level: 2, .markdown("Action items")),
        .task(depth: 0, done: false, .markdown("B")),
        .heading(level: 2, .markdown("Decisions")),
        .bullet(depth: 0, .markdown("C")),
      ]),
    Order(
      name: "no headings",
      summary: "We talked.\nThen we stopped.\n\n- One\n  - Two\n1. Three\n---",
      blocks: [
        .paragraph(.markdown("We talked.\nThen we stopped.")),
        .bullet(depth: 0, .markdown("One")),
        .bullet(depth: 1, .markdown("Two")),
        .numbered(depth: 0, number: 1, .markdown("Three")),
        .paragraph(.markdown("---")),
      ]),
    Order(
      name: "German text under the writer's headings",
      summary: """
        ## Overview
        Ein Gespräch.
        ## Decisions
        - Wir liefern
        ## Action items
        - Sam anrufen
        """,
      blocks: [
        .heading(level: 2, .markdown("Decisions")),
        .bullet(depth: 0, .markdown("Wir liefern")),
        .heading(level: 2, .markdown("Action items")),
        .task(depth: 0, done: false, .markdown("Sam anrufen")),
        .heading(level: 2, .markdown("Overview")),
        .paragraph(.markdown("Ein Gespräch.")),
      ]),
    Order(
      name: "translated headings keep the summary's order",
      summary: "## Überblick\nText\n## Entscheidungen\n- Ja",
      blocks: [
        .heading(level: 2, .markdown("Überblick")),
        .paragraph(.markdown("Text")),
        .heading(level: 2, .markdown("Entscheidungen")),
        .bullet(depth: 0, .markdown("Ja")),
      ]),
    Order(
      name: "a subsection stays with its moved section",
      summary: """
        ## Overview
        A call.
        ## Action items
        - Top
        ### For Sam
        - Call back
        ## Decisions
        ### Price
        - Keep it
        ## Open questions
        - Date
        """,
      blocks: [
        .heading(level: 2, .markdown("Decisions")),
        .heading(level: 3, .markdown("Price")),
        .bullet(depth: 0, .markdown("Keep it")),
        .heading(level: 2, .markdown("Action items")),
        .task(depth: 0, done: false, .markdown("Top")),
        .heading(level: 3, .markdown("For Sam")),
        .task(depth: 0, done: false, .markdown("Call back")),
        .heading(level: 2, .markdown("Overview")),
        .paragraph(.markdown("A call.")),
        .heading(level: 2, .markdown("Open questions")),
        .bullet(depth: 0, .markdown("Date")),
      ]),
    Order(
      name: "text before the first heading keeps its place in the rest of the summary",
      summary: "Intro.\n## Overview\nA call.\n## Decisions\n- A\n## Action items\n- B",
      blocks: [
        .heading(level: 2, .markdown("Decisions")),
        .bullet(depth: 0, .markdown("A")),
        .heading(level: 2, .markdown("Action items")),
        .task(depth: 0, done: false, .markdown("B")),
        .paragraph(.markdown("Intro.")),
        .heading(level: 2, .markdown("Overview")),
        .paragraph(.markdown("A call.")),
      ]),
    Order(
      name: "tick boxes",
      summary: "## Key points\n- [ ] Open\n## Action items\n- [ ] Call\n- [x] Sent\n- Plain",
      blocks: [
        .heading(level: 2, .markdown("Key points")),
        .task(depth: 0, done: false, .markdown("Open")),
        .heading(level: 2, .markdown("Action items")),
        .task(depth: 0, done: false, .markdown("Call")),
        .task(depth: 0, done: true, .markdown("Sent")),
        .task(depth: 0, done: false, .markdown("Plain")),
      ]),
  ]

  @Test("the summary's blocks are in the expected order", arguments: orders)
  func summaryOrder(_ order: Order) throws {
    let note = try #require(Self.note(Self.source(summary: order.summary)))
    #expect(note.blocks == order.blocks)
  }

  @Test func notesAndTranscriptFollowTheSummary() throws {
    let source = Self.source(
      summary: "Short.", ownNotes: "- mine",
      transcript: [
        .init(speaker: "Dana", seconds: 5, text: "Hello"),
        .init(speaker: "Sam", seconds: 3_605, text: "Bye"),
      ])
    let note = try #require(Self.note(source, NoteParts(transcript: true)))
    #expect(
      note.blocks == [
        .paragraph(.markdown("Short.")),
        .heading(level: 2, .plain("My notes")),
        .bullet(depth: 0, .markdown("mine")),
        .heading(level: 2, .plain("Transcript")),
        .paragraph(.plain("0:05 Dana: Hello")),
        .paragraph(.plain("1:00:05 Sam: Bye")),
      ])
  }

  @Test func aChosenPartWithNoTextIsLeftOut() throws {
    let note = try #require(Self.note(Self.source(summary: "Short.", ownNotes: " \n ")))
    #expect(note.blocks == [.paragraph(.markdown("Short."))])
  }

  @Test func noTextInAnyChosenPartGivesNoNote() {
    let source = Self.source(
      summary: "  ", transcript: [.init(speaker: "Dana", seconds: 1, text: "Hi")])
    #expect(Self.note(source) == nil)
  }

  @Test func namedSpeakersArePeopleAndOtherwiseInviteesAre() throws {
    let spoke = try #require(
      Self.note(Self.source(summary: "s", speakers: ["Dana"], invited: ["sam@acme.com"])))
    #expect(spoke.people == .init(heading: "People", names: ["Dana"], wereInTheCall: true))
    let invited = try #require(Self.note(Self.source(summary: "s", invited: ["sam@acme.com"])))
    #expect(
      invited.people == .init(heading: "Invited", names: ["sam@acme.com"], wereInTheCall: false))
    let nobody = try #require(Self.note(Self.source(summary: "s")))
    #expect(nobody.people == nil)
  }

  struct HashCase: Sendable, CustomTestStringConvertible {
    let name: String
    var parts = NoteParts(summary: true, ownNotes: true, transcript: true)
    var after: MeetingNoteSource
    let changes: Bool
    var testDescription: String { name }
  }

  private static let line = MeetingNoteSource.Line(speaker: "Dana", seconds: 5, text: "Hello")

  private static func hashSource(
    summary: String = "a", ownNotes: String = "b",
    line: MeetingNoteSource.Line = MeetingNoteBuilderTests.line,
    speakers: [String] = [], title: String = "Acme", date: Date = MeetingNoteBuilderTests.date
  ) -> MeetingNoteSource {
    source(
      summary: summary, ownNotes: ownNotes, transcript: [line], speakers: speakers, title: title,
      date: date)
  }

  static let hashCases: [HashCase] = [
    HashCase(name: "nothing changed", after: hashSource(), changes: false),
    HashCase(name: "chosen summary", after: hashSource(summary: "c"), changes: true),
    HashCase(name: "chosen notes", after: hashSource(ownNotes: "c"), changes: true),
    HashCase(
      name: "chosen transcript text",
      after: hashSource(line: .init(speaker: "Dana", seconds: 5, text: "Bye")), changes: true),
    HashCase(
      name: "chosen transcript speaker",
      after: hashSource(line: .init(speaker: "Sam", seconds: 5, text: "Hello")), changes: true),
    HashCase(
      name: "chosen transcript second",
      after: hashSource(line: .init(speaker: "Dana", seconds: 6, text: "Hello")), changes: true),
    HashCase(name: "title", after: hashSource(title: "New"), changes: true),
    HashCase(name: "date", after: hashSource(date: date + 86_400), changes: true),
    HashCase(name: "people", after: hashSource(speakers: ["Dana"]), changes: true),
    HashCase(
      name: "summary not chosen",
      parts: NoteParts(summary: false, ownNotes: true, transcript: true),
      after: hashSource(summary: "c"), changes: false),
    HashCase(
      name: "notes not chosen",
      parts: NoteParts(summary: true, ownNotes: false, transcript: true),
      after: hashSource(ownNotes: "c"), changes: false),
    HashCase(
      name: "transcript not chosen",
      parts: NoteParts(summary: true, ownNotes: true, transcript: false),
      after: hashSource(line: .init(speaker: "Sam", seconds: 6, text: "Bye")), changes: false),
  ]

  @Test("the hash changes only when something sent changes", arguments: hashCases)
  func theHashFollowsOnlyWhatIsSent(_ test: HashCase) {
    let before = MeetingNoteBuilder.sourceHash(of: Self.hashSource(), parts: test.parts)
    let after = MeetingNoteBuilder.sourceHash(of: test.after, parts: test.parts)
    #expect((before != after) == test.changes)
  }

  @Test func choosingDifferentPartsChangesTheHash() {
    let source = Self.hashSource()
    #expect(
      MeetingNoteBuilder.sourceHash(of: source, parts: NoteParts())
        != MeetingNoteBuilder.sourceHash(
          of: source, parts: NoteParts(summary: true, ownNotes: false, transcript: false)))
  }
}
