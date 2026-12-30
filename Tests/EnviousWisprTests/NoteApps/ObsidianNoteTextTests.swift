import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprNoteApps

/// When this fails, the user sees a broken note in their vault: unreadable properties, text
/// turned into formatting, a file that cannot be made, or a second copy of the same meeting.
@Suite(.tags(.productOutcome))
struct ObsidianNoteTextTests {
  private static let date = Date(timeIntervalSince1970: 1_798_027_200)
  private static let utc = TimeZone(secondsFromGMT: 0)!
  private static let id = UUID(uuidString: "3F2A91C4-0000-4000-8000-000000000001")!

  private static func note(
    title: String = "Pricing review with Acme", people: MeetingNote.People? = nil,
    blocks: [MeetingNote.Block] = []
  ) -> MeetingNote {
    MeetingNote(title: title, date: date, people: people, blocks: blocks)
  }

  @Test func aWholeNote() {
    let note = Self.note(
      people: .init(heading: "People", names: ["Dana Lee", "Sam [Ortiz]"], wereInTheCall: true),
      blocks: [
        .heading(level: 2, .markdown("Action items")),
        .task(depth: 0, done: false, .markdown("**Call** Sam")),
        .task(depth: 1, done: true, .markdown("Draft")),
        .numbered(depth: 0, number: 2, .markdown("Two")),
        .paragraph(.markdown("Done.")),
      ])
    let expected = """
      ---
      date: 2026-12-23
      people:
        - "[[Dana Lee]]"
        - "[[Sam Ortiz]]"
      enviousmeet-id: 3F2A91C4-0000-4000-8000-000000000001
      ---

      # Pricing review with Acme

      People: [[Dana Lee]], [[Sam Ortiz]]

      ## Action items

      - [ ] **Call** Sam
      \t- [x] Draft
      2. Two

      Done.

      """
    #expect(ObsidianNoteText.text(of: note, marker: Self.id, timeZone: Self.utc) == expected)
  }

  @Test func inviteesArePlainAndQuotedSafely() {
    let note = Self.note(
      people: .init(
        heading: "Invited", names: [#"Dana: "Lee""#, #"a\b_c"#], wereInTheCall: false))
    let expected = #"""
      ---
      date: 2026-12-23
      people:
        - "Dana: \"Lee\""
        - "a\\b_c"
      enviousmeet-id: 3F2A91C4-0000-4000-8000-000000000001
      ---

      # Pricing review with Acme

      Invited: Dana: "Lee", a\\b\_c

      """#
    #expect(ObsidianNoteText.text(of: note, marker: Self.id, timeZone: Self.utc) == expected)
  }

  struct Plain: Sendable {
    let input: String
    let written: String
  }

  static let plains: [Plain] = [
    Plain(input: "a*b_c [d] <e> `f` g|h $5", written: #"a\*b\_c \[d\] \<e> \`f\` g\|h \$5"#),
    Plain(input: "#tag and #1", written: ##"\#tag and #1"##),
    Plain(input: "%%hidden%% ==lit== a=b 5%", written: #"\%\%hidden\%\% \=\=lit\=\= a=b 5%"#),
    Plain(input: #"C:\new"#, written: #"C:\\new"#),
    Plain(input: "two\nlines", written: "two lines"),
  ]

  @Test("plain text is shown as it is", arguments: plains)
  func plainTextIsEscaped(_ plain: Plain) {
    let note = Self.note(title: "", blocks: [.paragraph(.plain(plain.input))])
    let text = ObsidianNoteText.text(of: note, marker: Self.id, timeZone: Self.utc)
    #expect(
      text == """
        ---
        date: 2026-12-23
        enviousmeet-id: 3F2A91C4-0000-4000-8000-000000000001
        ---

        \(plain.written)

        """)
  }

  struct Heading: Sendable {
    let title: String
    let line: String
  }

  static let headings: [Heading] = [
    Heading(title: #"A/B: "plan" [[x]] *y*"#, line: #"# A/B: "plan" \[\[x\]\] \*y\*"#),
    Heading(title: "#1 Launch 🚀", line: ##"# \#1 Launch 🚀"##),
    Heading(title: "פגישה_עם_דנה", line: #"# פגישה\_עם\_דנה"#),
    Heading(
      title: String(repeating: "a", count: 200), line: "# " + String(repeating: "a", count: 200)),
  ]

  @Test("the title is shown as it is", arguments: headings)
  func titleLine(_ heading: Heading) {
    let text = ObsidianNoteText.text(
      of: Self.note(title: heading.title), marker: Self.id, timeZone: Self.utc)
    #expect(
      text == """
        ---
        date: 2026-12-23
        enviousmeet-id: 3F2A91C4-0000-4000-8000-000000000001
        ---

        \(heading.line)

        """)
  }

  struct Name: Sendable {
    let title: String
    let file: String
  }

  static let names: [Name] = [
    Name(title: "Pricing review with Acme", file: "2026-12-23 Pricing review with Acme"),
    Name(title: #"A/B: "plan" [[x]] #1 ^|\*?<>"#, file: "2026-12-23 AB plan x 1"),
    Name(title: "  .hidden\n\tname\u{0007}  ", file: "2026-12-23 hidden name"),
    Name(title: "Launch 🚀", file: "2026-12-23 Launch 🚀"),
    Name(title: "פגישה עם דנה", file: "2026-12-23 פגישה עם דנה"),
    Name(title: "", file: "2026-12-23"),
    Name(title: "[]/:", file: "2026-12-23"),
    // 11 bytes of date and space leave 109.
    Name(
      title: String(repeating: "a", count: 200),
      file: "2026-12-23 " + String(repeating: "a", count: 109)),
    Name(
      title: String(repeating: "🚀", count: 50),
      file: "2026-12-23 " + String(repeating: "🚀", count: 27)),
  ]

  @Test("file names are safe", arguments: names)
  func fileNames(_ name: Name) {
    #expect(
      ObsidianNoteText.fileName(for: Self.note(title: name.title), timeZone: Self.utc)
        == name.file)
  }

  @Test func theDayIsTheUsersDay() throws {
    let west = try #require(TimeZone(secondsFromGMT: -13 * 3600))
    #expect(ObsidianNoteText.fileName(for: Self.note(title: ""), timeZone: west) == "2026-12-22")
  }

  @Test func ourIdIsReadBackFromTheProperties() {
    let text = ObsidianNoteText.text(of: Self.note(), marker: Self.id, timeZone: Self.utc)
    #expect(ObsidianNoteText.marker(in: text) == Self.id)
    #expect(ObsidianNoteText.marker(in: text[...]) == Self.id)
    #expect(
      ObsidianNoteText.marker(
        in: "---\r\nenviousmeet-id: \"3F2A91C4-0000-4000-8000-000000000001\"\r\n---\r\n")
        == Self.id)
  }

  @Test(
    "an id outside the properties is not ours",
    arguments: [
      "enviousmeet-id: 3F2A91C4-0000-4000-8000-000000000001",
      "---\ndate: 2026-12-23\n---\nenviousmeet-id: 3F2A91C4-0000-4000-8000-000000000001",
      "---\nenviousmeet-id: 3F2A91C4-0000-4000-8000-000000000001",
      "",
    ])
  func noMarker(_ text: String) {
    #expect(ObsidianNoteText.marker(in: text) == nil)
  }

  @Test("toggled AI summary checkboxes sync checked state and move sourceHash (#5747)")
  func summaryCheckboxSyncAndSourceHash() throws {
    let parts = NoteParts(summary: true, ownNotes: false, transcript: false)
    let headings = NoteHeadings(
      people: "People", invited: "Invited", myNotes: "Notes", transcript: "Transcript")
    let openSummary = "## Action items\n- [ ] Send deck\n- [ ] Book room"
    let doneSummary = try #require(MeetingSummaryCheckboxes.toggle(in: openSummary, lineIndex: 1))
    let openSource = MeetingNoteSource(
      title: "Review", date: Self.date, summary: openSummary)
    let doneSource = MeetingNoteSource(
      title: "Review", date: Self.date, summary: doneSummary)

    let openNote = try #require(MeetingNoteBuilder.note(from: openSource, parts: parts, headings: headings))
    let doneNote = try #require(MeetingNoteBuilder.note(from: doneSource, parts: parts, headings: headings))
    let openText = ObsidianNoteText.text(of: openNote, marker: Self.id, timeZone: Self.utc)
    let doneText = ObsidianNoteText.text(of: doneNote, marker: Self.id, timeZone: Self.utc)

    #expect(openText.contains("- [ ] Send deck"))
    #expect(openText.contains("- [ ] Book room"))
    #expect(doneText.contains("- [x] Send deck"))
    #expect(doneText.contains("- [ ] Book room"))
    #expect(
      MeetingNoteBuilder.sourceHash(of: openSource, parts: parts)
        != MeetingNoteBuilder.sourceHash(of: doneSource, parts: parts))
  }
}
