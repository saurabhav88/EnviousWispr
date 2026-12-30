import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprNoteApps

/// When these fail, the user sees stray marks, lost lines or plain bullets in the Notion page, or
/// we cannot find our own note again.
@Suite("Meeting note as Notion text (#5652)", .tags(.productOutcome))
struct NotionNoteTextTests {
  private static let marker = UUID(uuidString: "3F2A91C4-0000-4000-8000-000000000001")!

  private func text(
    _ blocks: [MeetingNote.Block], people: MeetingNote.People? = nil, locale: String = "en_US"
  ) -> String {
    NotionNoteText.text(
      of: MeetingNote(
        title: "Pricing review", date: Date(timeIntervalSince1970: 1_798_000_000), people: people,
        blocks: blocks),
      marker: Self.marker, locale: Locale(identifier: locale), timeZone: .gmt)
  }

  /// The note without its date line and its marker line.
  private func body(_ blocks: MeetingNote.Block...) throws -> String {
    let whole = text(blocks)
    let start = "December 23, 2026\n\n"
    let end = "\n\nEnviousMeet 3F2A91C4"
    try #require(whole.hasPrefix(start) && whole.hasSuffix(end))
    return String(whole.dropFirst(start.count).dropLast(end.count))
  }

  @Test("the whole note: date, people, headings, tick boxes, and our marker as the last line")
  func wholeNote() {
    let note = text(
      [
        .heading(level: 2, .markdown("Decisions")),
        .bullet(depth: 0, .markdown("Start with the **team** plan")),
        .heading(level: 2, .markdown("Action items")),
        .task(depth: 0, done: false, .markdown("Send the quote")),
        .task(depth: 0, done: true, .markdown("Book the room")),
        .heading(level: 2, .plain("Transcript")),
        .paragraph(.plain("0:05 Dana: 50% * 2 [draft] <b>")),
      ],
      people: MeetingNote.People(
        heading: "People", names: ["Dana Lee", " ", "Sam_O"], wereInTheCall: true))

    #expect(
      note == """
        December 23, 2026

        People: Dana Lee, Sam\\_O

        ## Decisions

        - Start with the **team** plan

        ## Action items

        - [ ] Send the quote
        - [x] Book the room

        ## Transcript

        0:05 Dana: 50% \\* 2 \\[draft\\] \\<b\\>

        EnviousMeet 3F2A91C4
        """)
  }

  @Test("a note with nothing in it still has its date and marker")
  func emptyNote() {
    #expect(text([]) == "December 23, 2026\n\nEnviousMeet 3F2A91C4")
  }

  @Test("a German date does not become a numbered list")
  func germanDate() {
    #expect(text([], locale: "de_DE").hasPrefix("23\\. Dezember 2026\n\n"))
  }

  @Test(
    "plain text shows exactly what was said",
    arguments: [
      ("a * b _c_ `d`", #"a \* b \_c\_ \`d\`"#),
      ("[x] <page> a > b", #"\[x\] \<page\> a \> b"#),
      ("$20 to $30 ~~no~~ a|b", #"\$20 to \$30 \~\~no\~\~ a\|b"#),
      (#"C:\new"#, #"C:\\new"#),
      ("# one #two", ##"\# one \#two"##),
      ("- one - two", #"\- one - two"#),
      ("+ one", #"\+ one"#),
      ("1. one 2. two", #"1\. one 2. two"#),
      ("12) one", #"12\) one"#),
      ("R&D &lt;b&gt;", #"R&D \&lt;b\&gt;"#),
      (":smile: at 1:00:05", #"\:smile: at 1:00:05"#),
      ("  two\nlines\u{2028}here ", "two lines here"),
    ])
  func plainText(input: String, expected: String) throws {
    #expect(try body(.paragraph(.plain(input))) == expected)
  }

  @Test(
    "the user's own marks stay, and what only Notion reads is shown as text",
    arguments: [
      ("**bold** and [a link](https://acme.com)", "**bold** and [a link](https://acme.com)"),
      ("a < b, <page url=\"x\">", #"a \< b, \<page url="x">"#),
      ("from $20 to $30", #"from \$20 to \$30"#),
      ("see [^1]", #"see \[^1]"#),
      (#"\<b> and \* stay"#, #"\<b> and \* stay"#),
      ("`<b> $1` then <b>", #"`<b> $1` then \<b>"#),
      ("``a ` <b>`` <i>", #"``a ` <b>`` \<i>"#),
      ("one ` tick <b>", #"one ` tick \<b>"#),
    ])
  func markdown(input: String, expected: String) throws {
    #expect(try body(.paragraph(.markdown(input))) == expected)
    #expect(try body(.bullet(depth: 0, .markdown(input))) == "- " + expected)
  }

  @Test("lines of the user's notes stay on their own lines, and a table stays a table")
  func lineEnds() throws {
    #expect(
      try body(.paragraph(.markdown("call Dana\nsend the quote\\\nbook")))
        == "call Dana\\\nsend the quote\\\nbook")
    for layout in ["| a | b |\n| --- | --- |\n| 1 | 2 |", "a | b\n--- | ---\n1 | 2", "one\n---"] {
      #expect(try body(.paragraph(.markdown(layout))) == layout)
    }
  }

  @Test("lists keep their levels, and never start so deep that they read as code")
  func nestedLists() throws {
    #expect(
      try body(
        .bullet(depth: 0, .plain("one")),
        .task(depth: 1, done: false, .plain("two")),
        .numbered(depth: 2, number: 3, .plain("three")),
        .bullet(depth: 0, .plain("four")),
        .bullet(depth: 3, .plain("five")),
        .paragraph(.plain("text")),
        .bullet(depth: 2, .plain("six")))
        == "- one\n\t- [ ] two\n\t\t3. three\n- four\n\t- five\n\ntext\n\n- six")
  }

  @Test("deep headings become the smallest one that Notion has")
  func headingLevels() throws {
    #expect(
      try body(.heading(level: 1, .plain("A")), .heading(level: 6, .plain("B"))) == "# A\n\n#### B")
  }

  @Test("code stays as it is, over blank lines too")
  func code() throws {
    #expect(
      try body(
        .paragraph(.markdown("run <this>:\n```swift\nlet a = \"<b>\"")),
        .paragraph(.markdown("let price = \"$5\"\n```\nthen $6")))
        == "run \\<this>:\n```swift\nlet a = \"<b>\"\n\nlet price = \"$5\"\n```\nthen \\$6")
  }

  @Test("code that nobody closed does not swallow the next part or our marker")
  func openCode() throws {
    #expect(
      try body(
        .paragraph(.markdown("~~~~\nlet a = 1")), .heading(level: 2, .plain("Transcript")))
        == "~~~~\nlet a = 1\n~~~~\n\n## Transcript")
    #expect(try body(.paragraph(.markdown("```\nlet a = 1"))) == "```\nlet a = 1\n```")
  }

  @Test("a note of 60,000 characters keeps every line and ends with our marker")
  func longNote() {
    let lines = (0..<1_000).map { "0:\($0) Dana: \(String(repeating: "word ", count: 11))end." }
    let note = text(lines.map { .paragraph(.plain($0)) })

    #expect(note.count > 60_000)
    #expect(
      note.components(separatedBy: "\n\n")
        == ["December 23, 2026"] + lines + ["EnviousMeet 3F2A91C4"])
  }

  @Test("toggled AI summary checkboxes sync checked state and move sourceHash (#5747)")
  func summaryCheckboxSyncAndSourceHash() throws {
    let parts = NoteParts(summary: true, ownNotes: false, transcript: false)
    let headings = NoteHeadings(
      people: "People", invited: "Invited", myNotes: "Notes", transcript: "Transcript")
    let date = Date(timeIntervalSince1970: 1_798_000_000)
    let openSummary = "## Action items\n- [ ] Send quote\n- [ ] Book room"
    let doneSummary = try #require(MeetingSummaryCheckboxes.toggle(in: openSummary, lineIndex: 2))
    let openSource = MeetingNoteSource(
      title: "Review", date: date, summary: openSummary)
    let doneSource = MeetingNoteSource(
      title: "Review", date: date, summary: doneSummary)

    let openNote = try #require(MeetingNoteBuilder.note(from: openSource, parts: parts, headings: headings))
    let doneNote = try #require(MeetingNoteBuilder.note(from: doneSource, parts: parts, headings: headings))
    let openText = NotionNoteText.text(
      of: openNote, marker: Self.marker, locale: Locale(identifier: "en_US"), timeZone: .gmt)
    let doneText = NotionNoteText.text(
      of: doneNote, marker: Self.marker, locale: Locale(identifier: "en_US"), timeZone: .gmt)

    #expect(openText.contains("- [ ] Send quote"))
    #expect(openText.contains("- [ ] Book room"))
    #expect(doneText.contains("- [ ] Send quote"))
    #expect(doneText.contains("- [x] Book room"))
    #expect(
      MeetingNoteBuilder.sourceHash(of: openSource, parts: parts)
        != MeetingNoteBuilder.sourceHash(of: doneSource, parts: parts))
  }
}
