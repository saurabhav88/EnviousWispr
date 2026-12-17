import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5414: the shared speech model table: its rows and the one column definition every screen
/// uses. Expected values are typed from the approved mockup, the founder's pictures
/// (2026-12-17) and the delivery manifests, never read from the table. When these fail, a model
/// list shows the wrong model, size, time, language count or best mark, or a screen's time
/// column measures the wrong thing.
@MainActor
@Suite("Speech model table (#5414)", .tags(.productOutcome))
struct SpeechModelTableTests {
  typealias Table = SpeechModelTable

  nonisolated static let cohereCodes: Set<String> = [
    "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
  ]
  nonisolated static let parakeetCodes: Set<String> = [
    "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it", "lv", "lt",
    "mt", "pl", "pt", "ro", "ru", "sk", "sl", "es", "sv", "uk",
  ]

  @Test("four models in order")
  func orderAndAvailability() {
    let all = Table.rows()
    #expect(all.map(\.model) == [.parakeet, .cohereLarge, .cohereSmall, .whisper])
    #expect(all.map(\.name) == ["Parakeet Ultra", "Cohere Large", "Cohere Small", "Whisper"])
    #expect(all.map(\.icon) == ["bolt.fill", "target", "leaf", "globe"])
    #expect(
      all.map { String(localized: $0.strength) } == [
        "Fastest", "Most accurate", "Smallest", "Most languages",
      ])
    #expect(all.map(Table.languagesText) == ["25", "14", "14", "99+"])
    #expect(all[0].languageCodes == Self.parakeetCodes)
    #expect(all[1].languageCodes == Self.cohereCodes && all[2].languageCodes == Self.cohereCodes)
    #expect(all[3].languageCodes == nil)
  }

  /// A model update changes its manifest; the size on screen must follow.
  @Test(
    "each size is its delivery manifest's total, shown in MB or GB",
    arguments: [
      (SpeechModelID.parakeet, "parakeet-delivery-manifest.json", "632 MB"),
      (.cohereLarge, "cohere-large-delivery-manifest.json", "1.4 GB"),
      (.cohereSmall, "cohere-small-delivery-manifest.json", "386 MB"),
      (.whisper, "whisper-delivery-manifest.json", "886 MB"),
    ])
  func sizeFollowsTheManifest(model: SpeechModelID, manifest: String, shown: String) throws {
    let row = Table.row(for: model)
    #expect(row.downloadBytes == (try EngineChoicePresentationTests.totalBytes(manifest)))
    #expect(Table.sizeText(bytes: row.downloadBytes) == shown)
  }

  @Test("size text switches to GB at 1,000 MB")
  func sizeThreshold() {
    #expect(Table.sizeText(bytes: 999_499_999) == "999 MB")
    #expect(Table.sizeText(bytes: 999_500_000) == "1.0 GB")
    #expect(Table.sizeText(bytes: 1_404_711_296) == "1.4 GB")
  }

  /// The founder's picture of Dictation Settings (2026-12-17): 0.3 s, 1.7 s, 0.6 s, 2.6 s;
  /// 25, 14, 14, 99+; 632 MB, 1.4 GB, 386 MB, 886 MB; green on 0.3 s, 99+ and 386 MB.
  @Test("every screen's columns: one definition, the time column the only difference")
  func cellsPerScreen() {
    let rows = Table.rows()
    let all = Set(rows.map(\.model))
    func column(_ time: Table.TimeColumn, _ column: Table.Column, timed: Set<SpeechModelID>? = nil)
      -> [String]
    {
      let cells = Table.cells(rows, time: time, timed: timed ?? all)
      return rows.map { row in
        guard let cell = cells[row.model]?[column] else { return "-" }
        return cell.isBest ? "*" + cell.text : cell.text
      }
    }
    #expect(Table.Column.allCases == [.time, .languages, .size])
    #expect(column(.wait, .time) == ["*0.3 s", "1.7 s", "0.6 s", "2.6 s"])
    // A 62-minute file: Parakeet at 150x is 24.8 s; Cohere Large at 17x is 219 s; Cohere Small
    // at 45x is 83 s; Whisper at 3600/310 is 320 s.
    #expect(column(.file(audioSeconds: 62 * 60), .time) == ["*25 s", "4 min", "1 min", "5 min"])
    // A one-hour meeting: 24 s, 212 s, 80 s, 310 s.
    #expect(column(.meeting, .time) == ["*24 s", "4 min", "1 min", "5 min"])
    for time in [Table.TimeColumn.wait, .file(audioSeconds: 600), .meeting] {
      #expect(column(time, .languages) == ["25", "14", "14", "*99+"], "\(time)")
      #expect(column(time, .size) == ["632 MB", "1.4 GB", "*386 MB", "886 MB"], "\(time)")
    }
    // A model that does not know the language has no time; the best goes to the next row.
    #expect(
      column(.wait, .time, timed: [.cohereLarge, .cohereSmall, .whisper])
        == ["-", "1.7 s", "*0.6 s", "2.6 s"])
    // One timed row: nothing to compare, so no mark.
    #expect(column(.wait, .time, timed: [.whisper]) == ["-", "-", "-", "2.6 s"])
  }

  @Test("each screen's time heading, note and word for its picked row")
  func timeColumnWords() {
    func words(_ time: Table.TimeColumn) -> [String] {
      [time.heading, time.note, time.pickedText].map { String(localized: $0) }
    }
    #expect(
      words(.wait) == [
        "Wait time", "Wait time: after 30 seconds of speech on an M1 Mac.", "In use",
      ])
    #expect(
      words(.file(audioSeconds: 60)) == [
        "Time", "Time: this file on an M1 Mac, speech to text only.", "Selected",
      ])
    #expect(
      words(.meeting) == [
        "Time", "Time: a 1-hour meeting on an M1 Mac, speech to text only.", "In use",
      ])
    #expect(
      [Table.Column.time, .languages, .size].map {
        String(localized: Table.heading($0, time: .wait))
      } == ["Wait time", "Languages", "Size"])
  }

  @Test("a file's or a meeting's time: whole seconds under 50 seconds, whole minutes from there")
  func longTimeText() {
    #expect(Table.longTimeText(seconds: 0.2) == "1 s", "never 0 s")
    #expect(Table.longTimeText(seconds: 49.4) == "49 s")
    #expect(Table.longTimeText(seconds: 50) == "1 min")
    #expect(Table.longTimeText(seconds: 89) == "1 min")
    #expect(Table.longTimeText(seconds: 90) == "2 min")
  }

  @Test("VoiceOver reads each value with its heading, in column order")
  func spokenCells() {
    let rows = Table.rows()
    let cells = Table.cells(rows, time: .wait, timed: Set(rows.map(\.model)))
    #expect(
      Table.spoken(cells[.cohereLarge] ?? [:], columns: Table.Column.allCases, time: .wait)
        == ["Wait time, 1.7 s", "Languages, 14", "Size, 1.4 GB"])
    #expect(
      Table.spoken(cells[.whisper] ?? [:], columns: [.size], time: .meeting) == ["Size, 886 MB"])
  }

  @Test("the example list names every example figure")
  func exampleFigures() {
    #expect(
      Table.exampleFigures() == [
        "Cohere Large wait time", "Cohere Small wait time", "Parakeet Ultra wait time",
        "Whisper wait time",
      ])
  }
}
