import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprNoteApps

/// When this fails, the user sees a broken note in Apple Notes: lost or garbled text, raw marks,
/// or no way for us to find the note again.
@Suite(.tags(.productOutcome))
struct AppleNotesTextTests {
  private static let id = UUID(uuidString: "3F2A91C4-0000-4000-8000-000000000001")!

  private static func html(_ note: MeetingNote) -> String {
    AppleNotesText.html(
      of: note, marker: id, locale: Locale(identifier: "en_US"),
      timeZone: TimeZone(secondsFromGMT: 0)!)
  }

  @Test func linkCodeAndStrikethrough() {
    let note = MeetingNote(
      title: "T", date: Date(timeIntervalSince1970: 1_798_027_200), people: nil,
      blocks: [
        .paragraph(.markdown("[Plan](https://example.com/?a=1&b=2)")),
        .paragraph(.markdown("`x < y`")),
        .paragraph(.markdown("~~old~~")),
      ])

    #expect(
      Self.html(note)
        == [
          "<h1>T</h1><div>December 23, 2026</div>",
          "<div><a href=\"https://example.com/?a=1&amp;b=2\">Plan</a></div>",
          "<div><tt>x &lt; y</tt></div>",
          "<div><s>old</s></div>",
          "<div><br></div><div>EnviousMeet 3F2A91C4</div>",
        ].joined())
  }

  @Test func aWholeNote() {
    let note = MeetingNote(
      title: "Acme <Q4> & \"Sam's\" 🎉", date: Date(timeIntervalSince1970: 1_798_027_200),
      people: .init(heading: "People", names: ["Dana Lee", "שרה"], wereInTheCall: true),
      blocks: [
        .heading(level: 2, .markdown("Action items")),
        .task(depth: 0, done: false, .markdown("**Call** Sam & <Kim>")),
        .task(depth: 1, done: true, .plain("**not bold**")),
        .numbered(depth: 1, number: 2, .markdown("*Two*")),
        .bullet(depth: 0, .plain("مرحبا")),
        .paragraph(.plain("line one\nline two")),
      ])

    #expect(
      Self.html(note)
        == [
          "<h1>Acme &lt;Q4&gt; &amp; &quot;Sam&#39;s&quot; 🎉</h1>",
          "<div>December 23, 2026</div><div>People: Dana Lee, שרה</div>",
          "<div><br></div><div><b>Action items</b></div>",
          "<ul><li><b>Call</b> Sam &amp; &lt;Kim&gt;",
          "<ul><li>**not bold**</li></ul>",
          "<ol start=\"2\"><li><i>Two</i></li></ol></li>",
          "<li>مرحبا</li></ul>",
          "<div>line one<br>line two</div>",
          "<div><br></div><div>EnviousMeet 3F2A91C4</div>",
        ].joined())
  }
}
