import EnviousWisprCore
import EnviousWisprServices
import Foundation

/// #5414: the four speech models as every model list shows them (Dictation Settings, Setup,
/// Transcribe a File, EnviousMeet): name, strength, icon, language count, download size and wait
/// time, and the one column definition every list shares (`Column`, `TimeColumn`, `cells`). One
/// table, so no two screens can disagree about a model.
///
/// Wait times are the app's own measurements on an M1 Mac with 8 GB (2026-12-17, #5414 tune run:
/// the median `Pipeline timing TOTAL`, stop to pasted text, polish off, 30 seconds of speech).
/// `SpeechModelTableTests` pins each value.
///
/// Never shows anything about stuck repeats.
enum SpeechModelTable {
  struct Row: Sendable, Identifiable {
    let model: SpeechModelID
    /// The verbatim product name ("Parakeet Ultra", "Cohere Large").
    let name: String
    let icon: String
    /// The short line under the name: what the model is best at.
    let strength: LocalizedStringResource
    let downloadBytes: Int64
    /// Seconds from stop to text after 30 seconds of speech on an M1 Mac, with a set language.
    let wait: Double
    /// The same on Automatic. Whisper first works out the language (about 7 s of the 11.8 s on
    /// the M1); every other model takes the same time either way.
    let waitOnAutomatic: Double

    var id: SpeechModelID { model }

    /// The wait the person meets: with their set language, or on Automatic.
    func waitSeconds(languageSet: Bool) -> Double { languageSet ? wait : waitOnAutomatic }

    /// The language codes the model knows, or nil when it knows every language (Whisper). The
    /// same authority as the language lock.
    var languageCodes: Set<String>? { LanguageLockOptions.lockableCodes(for: model.family) }
  }

  // MARK: - The table

  /// The rows a list shows, in order: Parakeet Ultra, Cohere Large, Cohere Small, Whisper.
  static func rows(parakeetModel: String = ParakeetModel.ultra.displayName) -> [Row] {
    [parakeet(parakeetModel), cohereLarge, cohereSmall, whisper]
  }

  /// The row for a model.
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

  // Measured waits (see the type's note): Parakeet 0.65 s, Cohere Small 0.93 s, Cohere Large
  // 2.1 s, Whisper 4.5 s with a set language and 11.8 s on Automatic.
  private static func parakeet(_ name: String) -> Row {
    Row(
      model: .parakeet, name: name, icon: "bolt.fill",
      strength: LocalizedStringResource(
        "Fastest",
        comment: "Speech model list: Parakeet Ultra's strength, the short line under its name."),
      downloadBytes: EngineChoicePresentation.fastDownloadBytes(parakeetModel: name),
      wait: 0.65, waitOnAutomatic: 0.65)
  }

  private static let cohereLarge = Row(
    model: .cohereLarge, name: SpeechModelID.cohereLarge.displayName, icon: "target",
    strength: LocalizedStringResource(
      "Most accurate",
      comment: "Speech model list: Cohere Large's strength, the short line under its name."),
    downloadBytes: cohereLargeDownloadBytes,
    wait: 2.1, waitOnAutomatic: 2.1)

  private static let cohereSmall = Row(
    model: .cohereSmall, name: SpeechModelID.cohereSmall.displayName, icon: "leaf",
    strength: LocalizedStringResource(
      "Smallest",
      comment: "Speech model list: Cohere Small's strength, the short line under its name."),
    downloadBytes: cohereSmallDownloadBytes,
    wait: 0.93, waitOnAutomatic: 0.93)

  private static let whisper = Row(
    model: .whisper, name: SpeechModelID.whisper.displayName, icon: "globe",
    strength: LocalizedStringResource(
      "Most languages",
      comment: "Speech model list: Whisper's strength, the short line under its name."),
    downloadBytes: EngineChoicePresentation.whisperDownloadBytes,
    wait: 4.5, waitOnAutomatic: 11.8)

  /// "en-GB" and "en_GB" are English: the engines only speak base codes.
  static func baseCode(_ code: String) -> String {
    String(code.lowercased().prefix { $0 != "-" && $0 != "_" })
  }

  // MARK: - The columns every list shares

  /// The value columns, in the order every list shows them, after the model's name.
  enum Column: Sendable, CaseIterable {
    case time, languages, size
  }

  /// What the time column measures: the one column that differs between screens.
  enum TimeColumn: Sendable, Equatable {
    /// The wait after 30 seconds of speech (Dictation Settings, Setup). `languageSet`: the
    /// person's language is set (Dictation Settings: the dictation language; Setup: the language
    /// chosen there); on Automatic Whisper's wait includes working out the language.
    case wait(languageSet: Bool)
    /// This file's speech-to-text time (Transcribe a File).
    case file(audioSeconds: Double)
    /// A one-hour meeting's speech-to-text time (EnviousMeet).
    case meeting

    /// The meetings' Time column is for a one-hour meeting.
    static let meetingSeconds: Double = 3600

    var heading: LocalizedStringResource {
      switch self {
      case .wait: SpeechModelTable.waitHeading
      case .file, .meeting: SpeechModelTable.timeHeading
      }
    }

    /// The line under the list that says what the time is.
    var note: LocalizedStringResource {
      switch self {
      case .wait: SpeechModelTable.waitNote
      case .file: SpeechModelTable.fileTimeNote
      case .meeting: SpeechModelTable.meetingTimeNote
      }
    }

    /// The word for the row picked here: "Selected" in Transcribe a File, where "In use" would
    /// read as dictation's, else "In use".
    var pickedText: LocalizedStringResource {
      switch self {
      case .wait, .meeting: SpeechModelChoice.inUseText
      case .file: SpeechModelChoice.selectedText
      }
    }

    /// The column's value for `row`, in seconds.
    func seconds(_ row: Row) -> Double {
      switch self {
      case .wait(let languageSet): row.waitSeconds(languageSet: languageSet)
      case .file(let audioSeconds):
        FileImportCoordinator.transcriptionSeconds(audioSeconds: audioSeconds, model: row.model)
      case .meeting:
        FileImportCoordinator.transcriptionSeconds(
          audioSeconds: Self.meetingSeconds, model: row.model)
      }
    }

    /// "0.3 s" for a wait; "31 s" or "4 min" for a file or a meeting.
    func text(seconds: Double) -> String {
      switch self {
      case .wait: EngineChoicePresentation.seconds(seconds)
      case .file, .meeting: SpeechModelTable.longTimeText(seconds: seconds)
      }
    }
  }

  /// One value under a column heading; `isBest` shows it in green.
  struct Cell: Sendable, Equatable {
    let text: String
    let isBest: Bool
  }

  /// Each row's cells. `timed`: the rows with a time (a model that does not know the language
  /// shows none). The best in each column is marked on exactly one row when at least two rows
  /// have a value: the shortest time, the most languages, the smallest download; a tie goes to
  /// the first row in list order.
  static func cells(_ rows: [Row], time: TimeColumn, timed: Set<SpeechModelID>)
    -> [SpeechModelID: [Column: Cell]]
  {
    func best<V: Comparable>(_ values: [(SpeechModelID, V)], _ pick: ([V]) -> V?)
      -> SpeechModelID?
    {
      guard values.count > 1, let target = pick(values.map(\.1)) else { return nil }
      return values.first { $0.1 == target }?.0
    }
    let seconds = rows.filter { timed.contains($0.model) }.map { ($0.model, time.seconds($0)) }
    let bestTime = best(seconds) { $0.min() }
    let bestLanguages = best(rows.map { ($0.model, $0.languageCodes?.count ?? Int.max) }) {
      $0.max()
    }
    let bestSize = best(rows.map { ($0.model, $0.downloadBytes) }) { $0.min() }
    var result: [SpeechModelID: [Column: Cell]] = [:]
    for row in rows {
      var cells: [Column: Cell] = [
        .languages: Cell(text: languagesText(row), isBest: row.model == bestLanguages),
        .size: Cell(text: sizeText(bytes: row.downloadBytes), isBest: row.model == bestSize),
      ]
      if let value = seconds.first(where: { $0.0 == row.model })?.1 {
        cells[.time] = Cell(text: time.text(seconds: value), isBest: row.model == bestTime)
      }
      result[row.model] = cells
    }
    return result
  }

  /// A column's heading.
  static func heading(_ column: Column, time: TimeColumn) -> LocalizedStringResource {
    switch column {
    case .time: time.heading
    case .languages: languagesHeading
    case .size: sizeHeading
    }
  }

  /// What VoiceOver reads for a row's cells, in column order: "Wait time, 0.3 s, Languages, 25".
  static func spoken(_ cells: [Column: Cell], columns: [Column], time: TimeColumn) -> [String] {
    columns.compactMap { column in
      guard let cell = cells[column] else { return nil }
      let label = String(localized: heading(column, time: time))
      return String(
        localized: "\(label), \(cell.text)",
        comment:
          "VoiceOver, speech model list: a column heading, then this row's value, as in Wait time, 0.3 s."
      )
    }
  }

  /// "25", "14", "99+": the Languages column.
  static func languagesText(_ row: Row) -> String {
    guard let codes = row.languageCodes else { return "99+" }
    return codes.count.formatted()
  }

  /// A file's or a meeting's time: whole seconds under 50 seconds ("31 s", never 0), else whole
  /// minutes ("4 min").
  static func longTimeText(seconds: Double) -> String {
    guard seconds >= 50 else { return EngineChoicePresentation.seconds(max(1, seconds.rounded())) }
    let minutes = Int((seconds / 60).rounded())
    return String(
      localized: "\(minutes) min",
      comment: "Speech model list in Transcribe a File and EnviousMeet: a time in minutes.")
  }

  // MARK: - Text

  static let modelHeading = LocalizedStringResource(
    "Model", comment: "Speech model table: column heading over the model names.")
  static let languagesHeading = LocalizedStringResource(
    "Languages",
    comment: "Speech model table: column heading over how many languages each model knows.")
  static let sizeHeading = LocalizedStringResource(
    "Size", comment: "Speech model table: column heading over each model's download size.")
  static let waitHeading = LocalizedStringResource(
    "Wait time",
    comment:
      "Speech model list: column heading over the wait after 30 seconds of speech.")
  /// #5414: Transcribe a File's and EnviousMeet's column over the speech-to-text time.
  static let timeHeading = LocalizedStringResource(
    "Time",
    comment:
      "Speech model list in Transcribe a File and EnviousMeet: column heading over the transcription time."
  )
  static let fileTimeNote = LocalizedStringResource(
    "Time: this file on an M1 Mac, speech to text only.",
    comment:
      "Speech model list in Transcribe a File: note under the list. M1 is Apple's chip name.")
  static let meetingTimeNote = LocalizedStringResource(
    "Time: a 1-hour meeting on an M1 Mac, speech to text only.",
    comment:
      "Speech model list in EnviousMeet: note under the list. M1 is Apple's chip name.")
  static let waitNote = LocalizedStringResource(
    "Wait time: after 30 seconds of speech on an M1 Mac.",
    comment:
      "Speech model list and Setup compare: note under the list. M1 is Apple's chip name.")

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
