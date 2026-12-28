import Testing

@testable import EnviousWisprServices

@Suite("The cursor's place in its line (#5556)", .tags(.productOutcome))
struct LineEdgesTests {
  /// "Hi" on the first line, "you" on the second.
  private static let text = Array("Hi\nyou")

  private static func read(_ location: Int, _ length: Int) -> LineEdges? {
    LineEdges.at(location: location, length: length, count: text.count) { text[$0].isNewline }
  }

  @Test(
    "A cursor is at the start and the end of its line only where the line starts and ends",
    arguments: [
      (0, 0, true, false), (1, 0, false, false), (2, 0, false, true), (3, 0, true, false),
      (6, 0, false, true), (3, 3, true, true), (50, 0, true, true),
    ])
  func findsTheLine(location: Int, length: Int, starts: Bool, ends: Bool) {
    #expect(Self.read(location, length) == LineEdges(startsLine: starts, endsLine: ends))
  }

  @Test(
    "No selection, or numbers that cannot be right, give no answer and do not stop the app",
    arguments: [
      (Int.max, 0), (Int.max, 1), (1, Int.max), (-1, 0), (3, -1), (Int.min, 0), (Int.min, -1),
    ])
  func refusesImpossibleNumbers(location: Int, length: Int) {
    #expect(Self.read(location, length) == nil)
  }
}
