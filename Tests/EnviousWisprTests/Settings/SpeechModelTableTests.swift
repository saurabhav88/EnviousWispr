import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit

/// #5414: the shared speech model table and list. Expected values are typed from the approved
/// mockup (`final-settings/lab3.js`) and the delivery manifests, never read from the table.
/// When these fail, a model list shows the wrong model, size, number or button.
@MainActor
@Suite("Speech model table and list (#5414)", .tags(.productOutcome))
struct SpeechModelTableTests {
  typealias Table = SpeechModelTable
  typealias List = SpeechModelChoice

  nonisolated static let cohereCodes: Set<String> = [
    "ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh",
  ]
  nonisolated static let parakeetCodes: Set<String> = [
    "bg", "hr", "cs", "da", "nl", "en", "et", "fi", "fr", "de", "el", "hu", "it", "lv", "lt",
    "mt", "pl", "pt", "ro", "ru", "sk", "sl", "es", "sv", "uk",
  ]

  @Test("four models in order, and two where Cohere is not offered (macOS 14)")
  func orderAndAvailability() {
    let all = Table.rows(cohereOffered: true)
    #expect(all.map(\.model) == [.parakeet, .cohereLarge, .cohereSmall, .whisper])
    #expect(all.map(\.name) == ["Parakeet Ultra", "Cohere Large", "Cohere Small", "Whisper"])
    #expect(all.map(\.icon) == ["bolt.fill", "target", "leaf", "globe"])
    #expect(
      all.map { String(localized: $0.strength) } == [
        "Fastest", "Most accurate", "Smallest", "Most languages",
      ])
    #expect(
      all.map { String(localized: $0.languageCount) } == [
        "25 languages", "14 languages", "14 languages", "99+ languages",
      ])
    #expect(Table.rows(cohereOffered: false).map(\.model) == [.parakeet, .whisper])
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

  @Test("a model shows no numbers for any language it does not know")
  func noNumbersOutsideTheModelsLanguages() {
    let rows = Table.rows(cohereOffered: true)
    let known: [SpeechModelID: Set<String>?] = [
      .parakeet: Self.parakeetCodes, .cohereLarge: Self.cohereCodes,
      .cohereSmall: Self.cohereCodes, .whisper: nil,
    ]
    let languages = LanguageCatalog.all.map(\.code).sorted()
    #expect(languages.count > 90)
    for language in languages {
      let numbers = Table.numbers(language: language, rows: rows)
      for row in rows {
        let cell = numbers[row.model]
        let knows = known[row.model].flatMap { $0 }?.contains(language) ?? true
        if knows {
          #expect(cell?.accuracy != .doesNotKnow, "\(row.name) \(language)")
          #expect(cell?.waitText != nil, "\(row.name) \(language)")
        } else {
          #expect(cell?.accuracy == .doesNotKnow, "\(row.name) \(language)")
          #expect(cell?.accuracyText == nil, "\(row.name) \(language)")
          #expect(cell?.waitText == nil, "\(row.name) \(language)")
        }
      }
    }
  }

  @Test("numbers for English, Japanese and an untested language")
  func numbersByLanguage() {
    let rows = Table.rows(cohereOffered: true)
    func column(_ language: String) -> [String] {
      let numbers = Table.numbers(language: language, rows: rows)
      return rows.map { numbers[$0.model]?.accuracyText ?? "-" }
    }
    func waits(_ language: String) -> [String] {
      let numbers = Table.numbers(language: language, rows: rows)
      return rows.map { numbers[$0.model]?.waitText ?? "-" }
    }
    #expect(column("en") == ["87%", "89%", "87%", "83%"])
    #expect(column("en-GB") == ["87%", "89%", "87%", "83%"])
    #expect(waits("en") == ["0.3 s", "1.7 s", "0.6 s", "2.6 s"])
    #expect(column("ja") == ["-", "97%", "96%", "95%"])
    #expect(column("ru") == ["Not tested", "-", "-", "Not tested"])
    #expect(column("hi") == ["-", "-", "-", "Not tested"])
  }

  @Test("the best value is marked on exactly one row per column")
  func bestMarks() {
    let rows = Table.rows(cohereOffered: true)
    func marked(_ language: String) -> (accuracy: [SpeechModelID], wait: [SpeechModelID]) {
      let numbers = Table.numbers(language: language, rows: rows)
      return (
        rows.map(\.model).filter { numbers[$0]?.isBestAccuracy == true },
        rows.map(\.model).filter { numbers[$0]?.isBestWait == true }
      )
    }
    #expect(marked("en").accuracy == [.cohereLarge])
    #expect(marked("en").wait == [.parakeet])
    #expect(marked("ja").accuracy == [.cohereLarge])
    #expect(marked("ja").wait == [.cohereSmall])
    // Two untested rows: no accuracy mark; the wait still has two values.
    #expect(marked("ru").accuracy == [])
    #expect(marked("ru").wait == [.parakeet])
    // One row knows Hindi: nothing to compare.
    #expect(marked("hi").accuracy == [])
    #expect(marked("hi").wait == [])
    for language in LanguageCatalog.all.map(\.code).sorted() {
      let numbers = Table.numbers(language: language, rows: rows)
      let percents = rows.filter {
        if case .percent = numbers[$0.model]?.accuracy { return true }
        return false
      }
      let waits = rows.filter { numbers[$0.model]?.waitSeconds != nil }
      let m = marked(language)
      #expect(m.accuracy.count == (percents.count > 1 ? 1 : 0), "\(language)")
      #expect(m.wait.count == (waits.count > 1 ? 1 : 0), "\(language)")
    }
  }

  @Test("the accuracy note counts characters for Japanese and Chinese")
  func accuracyNote() {
    let rows = Table.rows(cohereOffered: true)
    #expect(
      Table.accuracyNote(language: "ja", rows: rows)
        == "Accuracy: characters right in our Japanese test.")
    #expect(
      Table.accuracyNote(language: "zh", rows: rows)
        == "Accuracy: characters right in our Chinese test.")
    #expect(
      Table.accuracyNote(language: "en", rows: rows)
        == "Accuracy: words right in our English test.")
    #expect(
      Table.accuracyNote(language: "hi", rows: rows) == "Accuracy: we have not tested Hindi yet.")
    #expect(
      String(localized: Table.waitNote) == "Wait time: after 30 seconds of speech on an M1 Mac.")
    #expect(Table.numbersLanguage(locked: nil, macLanguage: "de-DE") == "de")
    #expect(Table.numbersLanguage(locked: "ja", macLanguage: "de-DE") == "ja")
  }

  @Test("every row state has one control, with its exact words")
  func controlPerState() {
    func words(_ install: List.Install, _ mode: List.Mode) -> String {
      switch List.trailing(for: install, mode: mode) {
      case .button(let action): String(localized: action.title)
      case .inUse: "✓ " + String(localized: List.inUseText)
      case .nothing: ""
      }
    }
    let choose: [(List.Install, String)] = [
      (.ready, "Use"),
      (.inUse, "✓ In use"),
      (.notDownloaded, "Download & use"),
      (.downloading(percent: 34), "Pause"),
      (.paused(percent: 34), "Resume"),
      (.failed(.connectionLost, saved: 47), "Resume"),
      (.failed(.noInternet, saved: nil), "Try Again"),
      (.failed(.noInternet, saved: 12), "Resume"),
      (.failed(.needsSpace(bytes: 400_000_000), saved: nil), "Try Again"),
      (.failed(.enoughSpaceNow, saved: 0), "Try Again"),
    ]
    for (install, expected) in choose {
      #expect(words(install, .choose) == expected, "\(install)")
    }
    let remove: [(List.Install, String)] = [
      (.ready, "Remove"),
      (.inUse, "Remove"),
      (.notDownloaded, ""),
      (.downloading(percent: 34), ""),
      (.paused(percent: 34), "Remove"),
      (.failed(.connectionLost, saved: 47), "Remove"),
      (.failed(.noInternet, saved: nil), ""),
    ]
    for (install, expected) in remove {
      #expect(words(install, .remove) == expected, "\(install)")
    }
  }

  @Test("the status line under the name")
  func statusLines() {
    let large = Table.row(for: .cohereLarge)
    func line(
      _ install: List.Install, _ warning: List.Warning? = nil, _ mode: List.Mode = .choose
    ) -> String? {
      List.status(for: List.Item(row: large, install: install, warning: warning), mode: mode)?
        .text
    }
    #expect(line(.notDownloaded) == nil)
    #expect(line(.downloading(percent: 34)) == "Downloading 34%")
    #expect(line(.paused(percent: 34)) == "Paused at 34%")
    #expect(
      line(.paused(percent: 34), .doesNotKnow(languageName: "Hindi")) == "Does not know Hindi")
    #expect(line(.ready, .doesNotKnow(languageName: "Hindi")) == "Does not know Hindi")
    #expect(line(.ready, .slowOnThisMac) == "May slow down this Mac")
    #expect(line(.failed(.noInternet, saved: nil)) == "No internet connection.")
    #expect(line(.failed(.noInternet, saved: 12)) == "No internet connection. 12% is saved.")
    #expect(line(.failed(.connectionLost, saved: 47)) == "Connection lost. 47% is saved.")
    #expect(
      line(.failed(.needsSpace(bytes: 400_000_000), saved: nil)) == "Needs 400 MB more space.")
    #expect(line(.failed(.enoughSpaceNow, saved: nil)) == "There is enough space now.")
    #expect(line(.inUse, nil, .remove) == "In use")
    #expect(line(.notDownloaded, nil, .remove) == "Not downloaded")
  }

  @Test("VoiceOver reads status, count, size and numbers and the action as the value")
  func accessibilityValue() {
    let rows = Table.rows(cohereOffered: true)
    let english = Table.numbers(language: "en", rows: rows)
    let large = List.Item(
      row: Table.row(for: .cohereLarge), install: .notDownloaded, numbers: english[.cohereLarge])
    #expect(
      List.accessibilityValue(for: large, mode: .choose)
        == "Most accurate, 14 languages · 1.4 GB, Accuracy, 89%, Wait time, 1.7 s, Download & use")
    let japanese = Table.numbers(language: "ja", rows: rows)
    let parakeet = List.Item(
      row: Table.row(for: .parakeet), install: .ready,
      warning: .doesNotKnow(languageName: "Japanese"), numbers: japanese[.parakeet])
    #expect(
      List.accessibilityValue(for: parakeet, mode: .choose)
        == "Does not know Japanese, 25 languages · 632 MB, Use")
    let whisper = List.Item(row: Table.row(for: .whisper), install: .ready)
    #expect(List.accessibilityValue(for: whisper, mode: .remove).hasSuffix(", Remove"))
  }

  @Test("the example list names every example figure")
  func exampleFigures() {
    let examples = Table.exampleFigures()
    // 9 Parakeet, 14 for each Cohere size, 14 Whisper accuracies; four wait times.
    #expect(examples.count == 55)
    #expect(Set(examples).count == 55)
    for line in [
      "Parakeet Ultra accuracy el", "Cohere Large accuracy ja", "Cohere Small accuracy vi",
      "Whisper accuracy zh", "Parakeet Ultra wait time", "Cohere Large wait time",
      "Cohere Small wait time", "Whisper wait time",
    ] {
      #expect(examples.contains(line), "\(line)")
    }
  }
}
