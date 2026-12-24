import EnviousWisprNoteApps
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore

/// #5652: when these fail, a note names people who were not in the call, or differs from the
/// meeting page it was made from.
@Suite("What a meeting's note is made from (#5652)", .tags(.productOutcome))
struct MeetingNoteSourceBuilderTests {
  private let record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])

  /// One turn per speaker id, each one word long.
  private func row(_ speakers: [String], names: [String: String]) -> Transcript {
    let text = Array(repeating: "word", count: speakers.count).joined(separator: " ")
    let turns = speakers.enumerated().map { index, speaker in
      Turn(
        id: "t\(index)", speakerId: speaker, startMs: index * 90_000, endMs: index * 90_000 + 500,
        originalTextRange: (index * 5)..<(index * 5 + 4), processedText: "Said \(index).",
        wasPolished: true)
    }
    return Transcript(
      text: text, backendType: .parakeet, speakerAnalysis: .labeled(count: speakers.count),
      speakerNames: names, turns: turns, meetingID: record.id)
  }

  private func source(
    _ row: Transcript?, echo: Set<String> = [], context: MeetingContext? = nil
  ) -> MeetingNoteSource {
    MeetingNoteSourceBuilder.source(
      record: record, row: row, info: MeetingHistoryInfo(echoTurnIDs: echo), context: context,
      summary: "S", ownNotes: "N")
  }

  @Test("People are the named speakers in the order they speak, never a label the app made")
  func namedSpeakersOnly() {
    let row = row(
      ["mic:you", "sys:1", "sys:2", "sys:3", "sys:2"],
      names: ["mic:you": "You", "sys:1": "Speaker 1", "sys:2": "Dana Li", "sys:3": "Aya"])
    #expect(source(row).speakers == ["Dana Li", "Aya"])
  }

  @Test("the transcript has the shown turns with the page's names and words, without echoes")
  func shownTurns() {
    let row = row(["mic:you", "sys:1", "sys:2"], names: ["mic:you": "You", "sys:1": "Dana Li"])
    let source = source(row, echo: ["t0"])
    #expect(
      source.transcript == [
        .init(speaker: "Dana Li", seconds: 90, text: "Said 1."),
        .init(speaker: "Unknown speaker", seconds: 180, text: "Said 2."),
      ])
    #expect(source.summary == "S")
    #expect(source.ownNotes == "N")
    #expect(source.date == record.createdAt)
  }

  @Test("Invited leaves out the user and everybody who declined, and a missing name is an address")
  func invited() {
    func fact(
      _ name: String?, _ email: String, _ status: AttendeeFact.Status = .accepted,
      isSelf: Bool = false
    ) -> MeetingFact {
      AttendeeFact(
        name: name, email: email, role: .required, status: status, isSelf: isSelf,
        isOrganizer: false
      ).fact(source: MeetingFact.eventKitSource, capturedAt: Date(timeIntervalSince1970: 0))
    }
    let context = MeetingContext(facts: [
      fact("Dana Li", "dana@acme.example"), fact("Li Wu", "li@acme.example", .declined),
      fact("Me", "me@own.example", isSelf: true), fact(nil, "ops@acme.example"),
    ])
    let source = source(nil, context: context)
    #expect(source.invited == ["Dana Li", "ops@acme.example"])
    #expect(source.speakers.isEmpty)
    #expect(source.transcript.isEmpty)
  }

  @Test("a transcript of another attempt is not used")
  func otherGeneration() {
    let row = row(["sys:1"], names: ["sys:1": "Dana Li"])
    let source = MeetingNoteSourceBuilder.source(
      record: record, row: row, info: nil, context: nil, summary: nil, ownNotes: nil)
    #expect(source.transcript.isEmpty)
    #expect(source.speakers.isEmpty)
  }
}
