import EnviousWisprCore
import EnviousWisprServices
import Foundation

/// #5414: the four speech models as every model list shows them (Dictation Settings, Setup,
/// Transcribe a File, EnviousMeet): name, strength, icon, language count, download size and wait
/// time, and the one column definition every list shares (`Column`, `TimeColumn`, `cells`). One
/// table, so no two screens can disagree about a model.
///
/// Every time a list shows comes from `figures(for:)`, the app's own measurements on one Mac;
/// each note under a list names that Mac. `SpeechModelTableTests` pins each value.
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
    /// Seconds from stop to text after 30 seconds of speech on the measured Mac, with a set
    /// language.
    let wait: Double
    /// The same on Automatic. Whisper first works out the language; every other model takes
    /// the same time either way.
    let waitOnAutomatic: Double
    /// Seconds of audio the model turns into text per second on the measured Mac, speech to
    /// text only: the Time column of Transcribe a File and EnviousMeet.
    let fileSpeed: Double

    var id: SpeechModelID { model }

    init(
      model: SpeechModelID, name: String, icon: String, strength: LocalizedStringResource,
      downloadBytes: Int64
    ) {
      let figures = SpeechModelTable.figures(for: model)
      self.model = model
      self.name = name
      self.icon = icon
      self.strength = strength
      self.downloadBytes = downloadBytes
      self.wait = figures.wait
      self.waitOnAutomatic = figures.waitOnAutomatic
      self.fileSpeed = figures.fileSpeed
    }

    /// The wait the person meets: with their set language, or on Automatic.
    func waitSeconds(languageSet: Bool) -> Double { languageSet ? wait : waitOnAutomatic }

    /// How long the measured Mac takes to turn `audioSeconds` into text, nothing else.
    func fileSeconds(audioSeconds: Double) -> Double { audioSeconds / fileSpeed }

    /// The language codes the model knows, or nil when it knows every language (Whisper). The
    /// same authority as the language lock.
    var languageCodes: Set<String>? { LanguageLockOptions.lockableCodes(for: model.family) }

    /// #5509: the languages the app offers for this model, in the order the language picker
    /// shows them. The same authority as the count and the language lock, so the list and the
    /// count cannot disagree; Whisper, which claims no restriction, lists the whole catalog.
    var languageEntries: [LanguageCatalog.Entry] {
      LanguageCatalog.sortedForDisplay.filter { LanguageLockOptions.knows(model, $0.code) }
    }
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

  // MARK: - The measured times

  struct Figures: Sendable, Equatable {
    let wait: Double
    let waitOnAutomatic: Double
    let fileSpeed: Double
  }

  /// The one place every time on a model list comes from: change these, from a new measurement
  /// on the Mac the notes under the lists name, when a model gets faster.
  ///
  /// Measured in the app on a Mac mini with an Apple M6 and 16 GB (macOS 27.0, 2026-12-17,
  /// #5414): `wait` and `waitOnAutomatic` are the median `Pipeline timing TOTAL`, stop to pasted
  /// text, polish off, after 30 seconds of speech (6 takes each, models shuffled); `fileSpeed`
  /// is a 3,586-second meeting through Transcribe a File, acceptance to the start of speaker
  /// labelling (median of 3 runs each).
  ///
  /// These are comparison figures for one named Mac, never a promise about the person's own
  /// Mac: the estimates for their own file ("Ready in about…", "Usually about…") stay on the M1
  /// (8 GB) numbers in `FileImportCoordinator`, and no timeout reads these.
  static func figures(for model: SpeechModelID) -> Figures {
    switch model {
    case .parakeet: Figures(wait: 0.245, waitOnAutomatic: 0.245, fileSpeed: 404)
    case .cohereSmall: Figures(wait: 0.283, waitOnAutomatic: 0.283, fileSpeed: 184)
    case .cohereLarge: Figures(wait: 0.502, waitOnAutomatic: 0.502, fileSpeed: 78.7)
    // Whisper on Automatic first works out the language: 2.7 s against 1.1 s with a set one.
    case .whisper: Figures(wait: 1.1, waitOnAutomatic: 2.7, fileSpeed: 48.5)
    }
  }

  private static func parakeet(_ name: String) -> Row {
    Row(
      model: .parakeet, name: name, icon: "bolt.fill",
      strength: LocalizedStringResource(
        "Fastest",
        comment: "Speech model list: Parakeet Ultra's strength, the short line under its name."),
      downloadBytes: EngineChoicePresentation.fastDownloadBytes(parakeetModel: name))
  }

  private static let cohereLarge = Row(
    model: .cohereLarge, name: SpeechModelID.cohereLarge.displayName, icon: "target",
    strength: LocalizedStringResource(
      "Most accurate",
      comment: "Speech model list: Cohere Large's strength, the short line under its name."),
    downloadBytes: cohereLargeDownloadBytes)

  private static let cohereSmall = Row(
    model: .cohereSmall, name: SpeechModelID.cohereSmall.displayName, icon: "leaf",
    strength: LocalizedStringResource(
      "Smallest",
      comment: "Speech model list: Cohere Small's strength, the short line under its name."),
    downloadBytes: cohereSmallDownloadBytes)

  private static let whisper = Row(
    model: .whisper, name: SpeechModelID.whisper.displayName, icon: "globe",
    strength: LocalizedStringResource(
      "Most languages",
      comment: "Speech model list: Whisper's strength, the short line under its name."),
    downloadBytes: EngineChoicePresentation.whisperDownloadBytes)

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
      // Transcribe a File says what its time is in full; the other lists keep their short
      // titles (#5613).
      case .file: SpeechModelTable.processingTimeHeading
      case .meeting: SpeechModelTable.timeHeading
      }
    }

    /// Whether the list also draws each time as a bar (#5613): Transcribe a File, whose models
    /// differ by minutes on a long file.
    var showsBars: Bool {
      switch self {
      case .file: true
      case .wait, .meeting: false
      }
    }

    /// The line under the list that says what the time is.
    var note: LocalizedStringResource {
      switch self {
      case .wait: SpeechModelTable.waitNote
      case .file(let audioSeconds): SpeechModelTable.fileTimeNote(audioSeconds: audioSeconds)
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
      case .file(let audioSeconds): row.fileSeconds(audioSeconds: audioSeconds)
      case .meeting: row.fileSeconds(audioSeconds: Self.meetingSeconds)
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

  /// A column's heading. `narrow` is the grid without time bars, where a value column holds one
  /// English word per line: Transcribe a File's two longer headings have their own texts there,
  /// because their German, Spanish and French words are wider than the column.
  static func heading(_ column: Column, time: TimeColumn, narrow: Bool = false)
    -> LocalizedStringResource
  {
    if narrow, case .file = time {
      switch column {
      case .time: return narrowProcessingTimeHeading
      case .languages: break
      case .size: return narrowDownloadSizeHeading
      }
    }
    return fullHeading(column, time: time)
  }

  private static func fullHeading(_ column: Column, time: TimeColumn) -> LocalizedStringResource {
    switch column {
    case .time: time.heading
    case .languages: languagesHeading
    case .size:
      // Transcribe a File also says whose size it is, in the engine cards' words (#5613).
      switch time {
      case .file: EngineChoicePresentation.downloadSizeLabel
      case .wait, .meeting: sizeHeading
      }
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

  /// #5509: the title of the language list a model's count opens, and the "?" button's name.
  static func languagesTitle(model name: String) -> String {
    String(
      localized: "Languages for \(name)",
      comment:
        "Speech model table: title of the list of languages a model offers, and the name of the ? button beside its language count. %@ is the model's name, such as Whisper."
    )
  }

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
  /// #5414: EnviousMeet's column over the speech-to-text time.
  static let timeHeading = LocalizedStringResource(
    "Time",
    comment:
      "Speech model list in EnviousMeet: column heading over the transcription time."
  )
  /// #5613: the title Transcribe a File's list shows over that column.
  static let processingTimeHeading = LocalizedStringResource(
    "Processing time",
    comment:
      "Speech model list in Transcribe a File: column heading over the time this file takes to turn into text."
  )
  private static let narrowProcessingTimeHeading = LocalizedStringResource(
    "speechModelTable.narrow.processingTime", defaultValue: "Processing time",
    comment:
      "Speech model list in Transcribe a File, small window: column heading over the time this file takes to turn into text. No word may be wider than 'Processing'; use one short word."
  )
  private static let narrowDownloadSizeHeading = LocalizedStringResource(
    "speechModelTable.narrow.downloadSize", defaultValue: "Download size",
    comment:
      "Speech model list in Transcribe a File, small window: column heading over each model's download size. No word may be wider than 'Processing'; use one short word."
  )
  static func fileTimeNote(audioSeconds: Double) -> LocalizedStringResource {
    let length = FileImportCoordinator.durationText(audioSeconds)
    return LocalizedStringResource(
      "Processing time is for this \(length) file on an M6 Mac, speech to text only.",
      comment:
        "Speech model list in Transcribe a File: note under the list. %@ is the file's length, such as 1 hr 3 min. M6 is Apple's chip name."
    )
  }
  static let meetingTimeNote = LocalizedStringResource(
    "Time: a 1-hour meeting on an M6 Mac, speech to text only.",
    comment:
      "Speech model list in EnviousMeet: note under the list. M6 is Apple's chip name.")
  static let waitNote = LocalizedStringResource(
    "Wait time: after 30 seconds of speech on an M6 Mac.",
    comment:
      "Speech model list and Setup compare: note under the list. M6 is Apple's chip name.")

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
