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

  /// The founder's picture of Dictation Settings (2026-12-17) with the times measured on the
  /// M6: 25, 14, 14, 99+; 632 MB, 1.4 GB, 386 MB, 886 MB; green on Parakeet's time, 99+ and
  /// 386 MB. Parakeet's 0.245 s shows as "0.2 s", Cohere Small's 0.283 s as "0.3 s".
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
    #expect(column(.wait(languageSet: true), .time) == ["*0.2 s", "0.5 s", "0.3 s", "1.1 s"])
    // Automatic: only Whisper's wait changes (it first works out the language).
    #expect(column(.wait(languageSet: false), .time) == ["*0.2 s", "0.5 s", "0.3 s", "2.7 s"])
    // A 62-minute file: Parakeet at 404x is 9.2 s; Cohere Large at 78.7x is 47.3 s; Cohere
    // Small at 184x is 20.2 s; Whisper at 48.5x is 76.7 s.
    #expect(column(.file(audioSeconds: 62 * 60), .time) == ["*9 s", "47 s", "20 s", "1 min"])
    // A one-hour meeting: 8.9 s, 45.7 s, 19.6 s, 74.2 s.
    #expect(column(.meeting, .time) == ["*9 s", "46 s", "20 s", "1 min"])
    for time in [Table.TimeColumn.wait(languageSet: true), .file(audioSeconds: 600), .meeting] {
      #expect(column(time, .languages) == ["25", "14", "14", "*99+"], "\(time)")
      #expect(column(time, .size) == ["632 MB", "1.4 GB", "*386 MB", "886 MB"], "\(time)")
    }
    // A model that does not know the language has no time; the best goes to the next row.
    #expect(
      column(.wait(languageSet: true), .time, timed: [.cohereLarge, .cohereSmall, .whisper])
        == ["-", "0.5 s", "*0.3 s", "1.1 s"])
    // One timed row: nothing to compare, so no mark.
    #expect(
      column(.wait(languageSet: true), .time, timed: [.whisper]) == ["-", "-", "-", "1.1 s"])
  }

  @Test("each screen's time heading, note and word for its picked row")
  func timeColumnWords() {
    func words(_ time: Table.TimeColumn) -> [String] {
      [time.heading, time.note, time.pickedText].map { String(localized: $0) }
    }
    #expect(
      words(.wait(languageSet: false)) == [
        "Wait time", "Wait time: after 30 seconds of speech on an M6 Mac.", "In use",
      ])
    #expect(
      words(.file(audioSeconds: 60)) == [
        "Processing time",
        "Processing time is for this 1 min file on an M6 Mac, speech to text only.", "Selected",
      ])
    #expect(
      words(.meeting) == [
        "Time", "Time: a 1-hour meeting on an M6 Mac, speech to text only.", "In use",
      ])
    #expect(
      [Table.Column.time, .languages, .size].map {
        String(localized: Table.heading($0, time: .wait(languageSet: true)))
      } == ["Wait time", "Languages", "Size"])
  }

  @Test("a wait time rounds a half up, in English and with a German decimal comma")
  func waitTextRoundsHalvesUp() {
    let de = Locale(identifier: "de_DE")
    let en = Locale(identifier: "en_US")
    let cases: [(Double, String, String)] = [
      (0.65, "0.7 s", "0,7 s"), (0.93, "0.9 s", "0,9 s"), (2.1, "2.1 s", "2,1 s"),
      (4.5, "4.5 s", "4,5 s"), (11.8, "11.8 s", "11,8 s"),
      // The M6 table's values.
      (0.245, "0.2 s", "0,2 s"), (0.283, "0.3 s", "0,3 s"), (0.502, "0.5 s", "0,5 s"),
      (1.1, "1.1 s", "1,1 s"), (2.7, "2.7 s", "2,7 s"),
    ]
    for (value, english, german) in cases {
      #expect(EngineChoicePresentation.seconds(value, locale: en) == english)
      #expect(EngineChoicePresentation.seconds(value, locale: de) == german)
    }
    #expect(EngineChoicePresentation.seconds(0.05, locale: en) == "0.1 s")
    #expect(EngineChoicePresentation.seconds(0.64, locale: en) == "0.6 s")
  }

  @Test("the stored Parakeet Ultra wait stays 0.245 and shows 0.2 s; file and meeting times")
  func storedWaitAndLongTimes() {
    let ultra = Table.rows().first { $0.model == .parakeet }
    #expect(ultra?.wait == 0.245, "the measured 0.245 is still stored for Parakeet")
    #expect(
      ultra.map { EngineChoicePresentation.seconds($0.wait, locale: Locale(identifier: "en_US")) }
        == "0.2 s", "and Parakeet's row shows 0.2 s")
    #expect(Table.longTimeText(seconds: 8.9) == "9 s")
    #expect(Table.longTimeText(seconds: 19.6) == "20 s")
    #expect(Table.longTimeText(seconds: 45.7) == "46 s")
    #expect(Table.longTimeText(seconds: 74.2) == "1 min")
    #expect(Table.longTimeText(seconds: 216.9) == "4 min")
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
    let time = Table.TimeColumn.wait(languageSet: true)
    let cells = Table.cells(rows, time: time, timed: Set(rows.map(\.model)))
    #expect(
      Table.spoken(cells[.cohereLarge] ?? [:], columns: Table.Column.allCases, time: time)
        == ["Wait time, 0.5 s", "Languages, 14", "Size, 1.4 GB"])
    #expect(
      Table.spoken(cells[.whisper] ?? [:], columns: [.size], time: .meeting) == ["Size, 886 MB"])
  }

  /// #5414 run on a Mac mini with an Apple M6 and 16 GB (macOS 27.0, 2026-12-17), the medians,
  /// typed here from the run's FIGURES-M6.md: wait = `Pipeline timing TOTAL` after 30 s of
  /// speech, polish off, 6 takes per model in shuffled order (Whisper with English set and on
  /// Automatic); file speed = audio seconds per second on a 3,586 s meeting, 3 runs each. A model
  /// update that changes a time must change it here, from a new measurement on that Mac.
  @Test(
    "every time on screen is its measurement",
    arguments: [
      (SpeechModelID.parakeet, 0.245, 0.245, 404.0),
      (.cohereSmall, 0.283, 0.283, 184.0),
      (.cohereLarge, 0.502, 0.502, 78.7),
      (.whisper, 1.1, 2.7, 48.5),
    ])
  func measuredTimes(model: SpeechModelID, set: Double, automatic: Double, speed: Double) {
    let row = Table.row(for: model)
    #expect(row.wait == set && row.waitOnAutomatic == automatic && row.fileSpeed == speed)
    #expect(Table.TimeColumn.wait(languageSet: true).seconds(row) == set)
    #expect(Table.TimeColumn.wait(languageSet: false).seconds(row) == automatic)
    #expect(Table.TimeColumn.file(audioSeconds: 600).seconds(row) == 600 / speed)
    #expect(Table.TimeColumn.meeting.seconds(row) == 3600 / speed)
  }

  /// The lists name the M6; a person's own file estimate must not. "Usually about 3 minutes for
  /// this file" keeps the M1 (8 GB) speeds from the #5414 tune run (median of five runs of a
  /// 3,586 s meeting), so it never promises a slower Mac less time than it needs.
  @Test(
    "a person's own file estimate keeps the M1 speeds, slower than the lists' M6",
    arguments: [
      (SpeechModelID.parakeet, 142.0), (.cohereSmall, 47.0), (.cohereLarge, 16.6), (.whisper, 11.5),
    ])
  func ownFileEstimateStaysOnTheM1(model: SpeechModelID, m1Speed: Double) {
    #expect(FileImportCoordinator.transcriptionSpeed(of: model) == m1Speed)
    #expect(FileImportCoordinator.transcriptionSpeed(of: model) < Table.row(for: model).fileSpeed)
    #expect(
      FileImportCoordinator.transcriptionSeconds(audioSeconds: 600, model: model)
        > Table.TimeColumn.file(audioSeconds: 600).seconds(Table.row(for: model)))
  }

  /// The strength words must stay true by the measured numbers: Parakeet waits least and reads
  /// files fastest, Cohere Small downloads least, Whisper knows the most languages. (Cohere
  /// Large's "Most accurate" is a mistake-rate claim this table does not hold.)
  @Test("the strength words follow the numbers")
  func strengthsFollowTheNumbers() {
    let rows = Table.rows()
    for languageSet in [true, false] {
      #expect(rows.min { $0.waitSeconds(languageSet: languageSet) < $1.waitSeconds(languageSet: languageSet) }?.model == .parakeet)
    }
    #expect(rows.max { $0.fileSpeed < $1.fileSpeed }?.model == .parakeet)
    #expect(rows.min { $0.downloadBytes < $1.downloadBytes }?.model == .cohereSmall)
    #expect(rows.first { $0.languageCodes == nil }?.model == .whisper)
  }
}
