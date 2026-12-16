import EnviousWisprCore
import EnviousWisprServices
import Foundation

/// #5414: the four speech models as every model list shows them (Settings, Setup, Transcribe a
/// File, EnviousMeet): name, strength, icon, language count, download size, accuracy per
/// language and wait time. One table, so no two screens can disagree about a model.
///
/// Accuracy and wait figures are typed as `Figure`: each says whether it is an example or a
/// measurement from the app. `exampleFigures()` lists every example still in the table, so a
/// release check can refuse to ship while one is left (plan section 11).
///
/// Never shows anything about stuck repeats.
enum SpeechModelTable {
  /// A number on screen and where it came from.
  struct Figure: Sendable, Equatable {
    enum Source: Sendable, Equatable {
      /// Typed from the approved mockup's public-clip benchmark (2026-12-15); not measured in
      /// the app. Shown until plan section 11's in-app measurement replaces it.
      case example
      /// Measured in the app (plan section 11).
      case measured
    }

    let value: Double
    let source: Source

    static func example(_ value: Double) -> Figure { Figure(value: value, source: .example) }
  }

  struct Row: Sendable, Identifiable {
    let model: SpeechModelID
    /// The verbatim product name ("Parakeet Ultra", "Cohere Large").
    let name: String
    let icon: String
    /// The short line under the name: what the model is best at.
    let strength: LocalizedStringResource
    let downloadBytes: Int64
    /// Error percent per language code (words, or characters for Japanese and Chinese), from
    /// which the list shows accuracy as `100 - error`. A code the model knows but that is
    /// missing here shows "Not tested".
    let errorPercent: [String: Figure]
    /// Seconds from stop to text after 30 seconds of speech on an M1 Mac.
    let wait: Figure

    var id: SpeechModelID { model }

    /// The language codes the model knows, or nil when it knows every language (Whisper). The
    /// same authority as the language lock.
    var languageCodes: Set<String>? { LanguageLockOptions.lockableCodes(for: model.family) }

    func knows(_ language: String) -> Bool {
      LanguageLockOptions.isLockHonoured(SpeechModelTable.baseCode(language), in: languageCodes)
    }

    /// "25 languages", "14 languages", "99+ languages".
    var languageCount: LocalizedStringResource {
      guard let codes = languageCodes else {
        return LocalizedStringResource(
          "99+ languages", comment: "Speech model list: Whisper's language count.")
      }
      return LocalizedStringResource(
        "\(codes.count) languages",
        comment:
          "Speech model list: how many languages a model knows, as in 25 languages or 14 languages."
      )
    }

    /// "14 languages · 1.4 GB".
    var languageCountAndSize: String {
      let count = String(localized: languageCount)
      let size = SpeechModelTable.sizeText(bytes: downloadBytes)
      return String(
        localized: "\(count) · \(size)",
        comment:
          "Speech model list: language count, then download size, as in 14 languages · 1.4 GB.")
    }
  }

  /// What one row shows in the Accuracy column for a language.
  enum Accuracy: Sendable, Equatable {
    /// The model does not know the language: the row shows no numbers.
    case doesNotKnow
    /// The model knows the language but we did not measure it.
    case notTested
    /// Whole percent right.
    case percent(Int)
  }

  /// One row's numbers for one language. Wait is nil when the model does not know the language.
  struct Numbers: Sendable, Equatable {
    let accuracy: Accuracy
    let waitSeconds: Double?
    /// The best accuracy among the rows; at most one row per list.
    let isBestAccuracy: Bool
    /// The shortest wait among the rows; at most one row per list.
    let isBestWait: Bool
    /// #5414: the wait column's text when it is not a wait in seconds (Transcribe a File's
    /// Time column: "4 min"). Nil shows `waitSeconds` as seconds.
    var waitDisplay: String? = nil

    var accuracyText: String? {
      switch accuracy {
      case .doesNotKnow: nil
      case .notTested: String(localized: SpeechModelTable.notTested)
      case .percent(let value):
        String(
          localized: "\(value)%", comment: "Speech model list: an accuracy figure, as in 97%.")
      }
    }

    var waitText: String? { waitDisplay ?? waitSeconds.map(EngineChoicePresentation.seconds) }
  }

  // MARK: - The table

  /// Every model in list order, Cohere included. Screens read `rows(cohereOffered:)`.
  static func allRows(parakeetModel: String = ParakeetModel.ultra.displayName) -> [Row] {
    [parakeet(parakeetModel), cohereLarge, cohereSmall, whisper]
  }

  /// The rows a list shows, in order: Parakeet Ultra, Cohere Large, Cohere Small, Whisper.
  /// `cohereOffered` is `CohereModels.isOffered` live (false on macOS 14, where the Cohere rows
  /// are absent); tests pass either value.
  static func rows(
    cohereOffered: Bool, parakeetModel: String = ParakeetModel.ultra.displayName
  ) -> [Row] {
    allRows(parakeetModel: parakeetModel).filter { cohereOffered || $0.model.family != .cohere }
  }

  /// The row for a model, whether or not this Mac offers it.
  static func row(for model: SpeechModelID) -> Row {
    switch model {
    case .parakeet: parakeet(ParakeetModel.ultra.displayName)
    case .cohereLarge: cohereLarge
    case .cohereSmall: cohereSmall
    case .whisper: whisper
    }
  }

  /// #5414: the `totalBytes` of `cohere-large-delivery-manifest.json` and
  /// `cohere-small-delivery-manifest.json`. A test pins each to its manifest.
  static let cohereLargeDownloadBytes: Int64 = 1_404_711_296
  static let cohereSmallDownloadBytes: Int64 = 385_788_960

  // Example figures: the approved Settings mockup's benchmark (2026-12-15, public clips), as
  // error percent. Plan section 11 replaces them with in-app measurements.
  private static func parakeet(_ name: String) -> Row {
    Row(
      model: .parakeet, name: name, icon: "bolt.fill",
      strength: LocalizedStringResource(
        "Fastest",
        comment: "Speech model list: Parakeet Ultra's strength, the short line under its name."),
      downloadBytes: EngineChoicePresentation.fastDownloadBytes(parakeetModel: name),
      errorPercent: examples([
        "en": 12.7, "de": 5.0, "el": 33.0, "es": 2.0, "fr": 5.2, "it": 3.0, "nl": 6.6,
        "pl": 7.0, "pt": 3.8,
      ]),
      wait: .example(0.3))
  }

  private static let cohereLarge = Row(
    model: .cohereLarge, name: SpeechModelID.cohereLarge.displayName, icon: "target",
    strength: LocalizedStringResource(
      "Most accurate",
      comment: "Speech model list: Cohere Large's strength, the short line under its name."),
    downloadBytes: cohereLargeDownloadBytes,
    errorPercent: examples([
      "en": 10.8, "ar": 8.4, "de": 2.4, "el": 5.1, "es": 1.5, "fr": 3.2, "it": 1.4, "ja": 2.9,
      "ko": 8.4, "nl": 3.7, "pl": 3.0, "pt": 2.4, "vi": 2.7, "zh": 7.1,
    ]),
    wait: .example(1.7))

  private static let cohereSmall = Row(
    model: .cohereSmall, name: SpeechModelID.cohereSmall.displayName, icon: "leaf",
    strength: LocalizedStringResource(
      "Smallest",
      comment: "Speech model list: Cohere Small's strength, the short line under its name."),
    downloadBytes: cohereSmallDownloadBytes,
    errorPercent: examples([
      "en": 13.2, "ar": 9.4, "de": 3.7, "el": 8.8, "es": 2.3, "fr": 4.9, "it": 2.1, "ja": 4.5,
      "ko": 10.6, "nl": 5.0, "pl": 5.8, "pt": 3.2, "vi": 6.1, "zh": 8.5,
    ]),
    wait: .example(0.6))

  private static let whisper = Row(
    model: .whisper, name: SpeechModelID.whisper.displayName, icon: "globe",
    strength: LocalizedStringResource(
      "Most languages",
      comment: "Speech model list: Whisper's strength, the short line under its name."),
    downloadBytes: EngineChoicePresentation.whisperDownloadBytes,
    errorPercent: examples([
      "en": 16.9, "ar": 13.8, "de": 4.4, "el": 15.2, "es": 2.4, "fr": 5.0, "it": 3.3, "ja": 5.1,
      "ko": 13.4, "nl": 5.8, "pl": 5.9, "pt": 3.8, "vi": 10.0, "zh": 8.9,
    ]),
    wait: .example(2.6))

  private static func examples(_ values: [String: Double]) -> [String: Figure] {
    values.mapValues(Figure.example)
  }

  /// Every figure still marked as an example, one line each ("Cohere Large accuracy ja",
  /// "Whisper wait time"), sorted. A release check fails while this is not empty.
  static func exampleFigures() -> [String] {
    allRows().flatMap { row in
      let accuracy = row.errorPercent.filter { $0.value.source == .example }.keys
        .map { "\(row.name) accuracy \($0)" }
      let wait = row.wait.source == .example ? ["\(row.name) wait time"] : []
      return accuracy + wait
    }.sorted()
  }

  // MARK: - Numbers for a language

  /// The language the numbers are for: the locked language, or on Automatic the Mac's language.
  static func numbersLanguage(locked: String?, macLanguage: String) -> String {
    baseCode(locked ?? macLanguage)
  }

  /// The Mac's language code, for Automatic. The Mac's own language, not the app's: someone with
  /// a Japanese Mac and an English app dictates Japanese.
  static var macLanguage: String { SetupAdvice.macLanguageCode ?? "en" }

  /// "en-GB" and "en_GB" are English: the engines only speak base codes.
  static func baseCode(_ code: String) -> String {
    String(code.lowercased().prefix { $0 != "-" && $0 != "_" })
  }

  /// Each row's numbers for `language`. The best accuracy and the shortest wait are each marked
  /// on exactly one row when at least two rows have a value in that column; a tie goes to the
  /// first row in list order.
  static func numbers(language: String, rows: [Row]) -> [SpeechModelID: Numbers] {
    let code = baseCode(language)
    func accuracy(_ row: Row) -> Accuracy {
      guard row.knows(code) else { return .doesNotKnow }
      guard let error = row.errorPercent[code] else { return .notTested }
      return .percent(Int((100 - error.value).rounded()))
    }
    let accuracies = rows.map { ($0.model, accuracy($0)) }
    let percents = accuracies.compactMap { model, value -> (SpeechModelID, Int)? in
      if case .percent(let p) = value { return (model, p) }
      return nil
    }
    let waits = rows.filter { $0.knows(code) }.map { ($0.model, $0.wait.value) }
    let bestAccuracy =
      percents.count > 1 ? percents.first { $0.1 == percents.map(\.1).max() }?.0 : nil
    let bestWait = waits.count > 1 ? waits.first { $0.1 == waits.map(\.1).min() }?.0 : nil

    var result: [SpeechModelID: Numbers] = [:]
    for (row, (_, value)) in zip(rows, accuracies) {
      result[row.model] = Numbers(
        accuracy: value,
        waitSeconds: value == .doesNotKnow ? nil : row.wait.value,
        isBestAccuracy: row.model == bestAccuracy,
        isBestWait: row.model == bestWait)
    }
    return result
  }

  // MARK: - Text

  static let notTested = LocalizedStringResource(
    "Not tested",
    comment:
      "Speech model list: in the Accuracy column when we have no test for this language. Also Setup speech card value."
  )
  static let accuracyHeading = LocalizedStringResource(
    "Accuracy", comment: "Speech model list: column heading over the accuracy figures.")
  static let waitHeading = LocalizedStringResource(
    "Wait time",
    comment:
      "Speech model list: column heading over the wait after 30 seconds of speech.")
  /// #5414: Transcribe a File's column over this file's speech-to-text time, and its note.
  static let timeHeading = LocalizedStringResource(
    "Time",
    comment:
      "Speech model list in Transcribe a File and EnviousMeet: column heading over the transcription time."
  )
  static let fileTimeNote = LocalizedStringResource(
    "Time: this file on an M1 Mac, speech to text only.",
    comment:
      "Speech model list in Transcribe a File: note under the list. M1 is Apple's chip name.")
  static let waitNote = LocalizedStringResource(
    "Wait time: after 30 seconds of speech on an M1 Mac.",
    comment:
      "Speech model list and Setup compare: note under the list. M1 is Apple's chip name.")

  /// The accuracy note under the list for `language`: words, or characters for Japanese and
  /// Chinese, or "not tested" when no row has a figure for it.
  static func accuracyNote(language: String, rows: [Row]) -> String {
    let code = baseCode(language)
    let name = LanguageCatalog.entry(for: code).nameInSentence
    guard rows.contains(where: { $0.knows(code) && $0.errorPercent[code] != nil }) else {
      return String(
        localized: "Accuracy: we have not tested \(name) yet.",
        comment:
          "Speech model list and Setup compare: note under the list when the language has no test. %@ is the language name."
      )
    }
    if ["ja", "zh"].contains(code) {
      return String(
        localized: "Accuracy: characters right in our \(name) test.",
        comment:
          "Speech model list and Setup compare: note under the list, for Japanese and Chinese. %@ is the language name."
      )
    }
    return String(
      localized: "Accuracy: words right in our \(name) test.",
      comment:
        "Speech model list and Setup compare: note under the list. %@ is a language name, such as English."
    )
  }

  /// A download size: GB with one decimal from 1,000 MB ("1.4 GB"), whole MB below ("386 MB").
  /// The number follows the Mac's region.
  static func sizeText(bytes: Int64) -> String {
    let megabytes = Int((Double(bytes) / 1_000_000).rounded())
    guard megabytes >= 1_000 else {
      return String(localized: EngineChoicePresentation.downloadSize(bytes: bytes))
    }
    let gigabytes = (Double(bytes) / 1_000_000_000).formatted(
      .number.precision(.fractionLength(1)))
    return String(
      localized: "\(gigabytes) GB",
      comment: "Speech model list: a download of 1,000 MB or more, as in 1.4 GB.")
  }
}

extension SpeechModelTable {
  /// The live rows for this Mac: the Cohere rows only where `CohereModels` offers them.
  @MainActor static var offeredRows: [Row] { rows(cohereOffered: CohereModels.isOffered) }
}
