import EnviousWisprCore
import SwiftUI

/// #5414: what the speech model table (`SpeechModelPickTable`) shows on every screen that picks a
/// model (Dictation Settings, Transcribe a File, EnviousMeet), apart from its view: the row values
/// the caller hands in, the radio, the one right-hand control, the line under the name, what a
/// press does, what VoiceOver reads and the column sizes. Not generic, so every screen shares one
/// set of types. Founder's pictures (2026-12-17): Wait time (or Time), Languages and Size
/// columns, no Accuracy, the picked row tinted and outlined.
enum SpeechModelChoice {
  enum Mode: Sendable, Equatable {
    /// Pick a model: the value columns, Download & use / Pause / Resume / Try Again.
    case choose
    /// Remove a model: the Size column, a red Remove on every row with something on this Mac.
    case remove
  }

  /// Where a model stands on this Mac.
  enum Install: Sendable, Equatable {
    case ready
    /// Ready, and the one this screen uses now (Transcribe a File: the file's).
    case inUse
    case notDownloaded
    case downloading(percent: Int)
    case paused(percent: Int)
    /// The download stopped; `saved` is the percent kept, nil when nothing was kept.
    case failed(Failure, saved: Int?)
  }

  enum Failure: Sendable, Equatable {
    case noInternet
    case connectionLost
    /// The disk is short by `bytes`.
    case needsSpace(bytes: Int64)
    /// After a full-disk stop, enough space was freed: Try Again will work.
    case enoughSpaceNow
    /// Parakeet: the model is on this Mac but stopped loading after its tries (#3546 row T).
    /// Try Again grants a new round of tries and loads it now; it downloads nothing.
    case couldNotLoad
  }

  /// #5414: Parakeet's background Ultra download while the older Parakeet v3 serves (#3546). The
  /// row stays ready or in use (v3 works and stays selectable); its right-hand control shows the
  /// download with its stop button (Pause), or Resume once paused. A failed upgrade shows
  /// nothing, as in 2.6.3: it tries again by itself.
  enum Upgrade: Sendable, Equatable {
    case downloading(percent: Int)
    case paused
  }

  /// A warning that replaces the model's strength under its name.
  enum Warning: Sendable, Equatable {
    /// The model cannot transcribe the chosen language; the name is already translated.
    case doesNotKnow(languageName: String)
    /// Cohere Large where Cohere Small is suggested instead (`CohereSizeAdvice`).
    case slowOnThisMac
  }

  struct Item: Sendable, Identifiable {
    let row: SpeechModelTable.Row
    let install: Install
    var warning: Warning? = nil
    /// From `SpeechModelTable.cells`; a missing column shows no value.
    var cells: [SpeechModelTable.Column: SpeechModelTable.Cell] = [:]
    /// Remove mode: who uses the model ("Dictation and EnviousMeet"), already in words. Nil shows
    /// "In use" for the row in use and nothing for the others.
    var usedBy: String? = nil
    /// Remove mode: files of this model are still on this Mac though it is not installed (a
    /// removal or download that stopped part way, #4578). Its row offers to remove them.
    var leftovers = false
    /// Parakeet only: its background Ultra download while v3 serves.
    var upgrade: Upgrade? = nil

    var id: SpeechModelID { row.model }
  }

  enum Action: Sendable, Equatable, CaseIterable {
    case use, download, pause, resume, tryAgain, remove, removeLeftovers

    var title: LocalizedStringResource {
      switch self {
      case .use:
        LocalizedStringResource(
          "Use",
          comment: "Speech model list: button that switches to a model already on this Mac.")
      case .download:
        LocalizedStringResource(
          "Download & use",
          comment:
            "Speech model list: button that downloads a model and switches to it when ready.")
      case .pause:
        LocalizedStringResource("Pause", comment: "Speech model list: pauses a model download.")
      case .resume:
        LocalizedStringResource(
          "Resume", comment: "Speech model list: resumes a paused model download.")
      case .tryAgain:
        LocalizedStringResource(
          "Try Again", comment: "Speech model list: retries a failed model download.")
      case .remove:
        LocalizedStringResource(
          "Remove",
          comment: "Speech model list, Remove a model: deletes a model from this Mac.")
      case .removeLeftovers:
        LocalizedStringResource(
          "Remove leftover files",
          comment:
            "Speech engine settings, engine card: a removal stopped part-way and left model files on this Mac; this deletes them."
        )
      }
    }
  }

  /// One closure per action, each given the row's model.
  struct Actions {
    var use: (SpeechModelID) -> Void
    var download: (SpeechModelID) -> Void
    var pause: (SpeechModelID) -> Void
    var resume: (SpeechModelID) -> Void
    var tryAgain: (SpeechModelID) -> Void
    var remove: (SpeechModelID) -> Void
    /// Remove a model: deletes the files a stopped removal or download left. Only Settings'
    /// lists offer it.
    var removeLeftovers: (SpeechModelID) -> Void = { _ in }
    /// Pressing the row in use (the list closes). Nil: that row does nothing.
    var selectInUse: (() -> Void)? = nil
    /// The "Remove a model" link after a full-disk stop. Nil hides the link.
    var removeAModel: (() -> Void)? = nil

    func perform(_ action: Action, on model: SpeechModelID) {
      switch action {
      case .use: use(model)
      case .download: download(model)
      case .pause: pause(model)
      case .resume: resume(model)
      case .tryAgain: tryAgain(model)
      case .remove: remove(model)
      case .removeLeftovers: removeLeftovers(model)
      }
    }
  }

  /// The line under a row's name when something is going on, else the strength shows.
  struct Status: Sendable, Equatable {
    enum Tone: Sendable, Equatable { case plain, warning, success }
    let text: String
    let tone: Tone
    /// Show the inline "Remove a model" link (full disk).
    var offersRemoveAModel = false
  }

  /// What stands in the radio's place.
  enum Lead: Sendable, Equatable {
    /// On this Mac (or arriving): a radio, filled for the model in use.
    case radio(selected: Bool)
    /// Not on this Mac: the download mark.
    case download
    /// Remove a model: nothing to choose, so no radio.
    case none
  }

  /// The one thing at a row's right.
  enum Right: Sendable, Equatable {
    case nothing
    case button(Action)
    /// Progress text, bar and the stop button (which pauses: the part stays on this Mac).
    case progress(percent: Int)
  }

  // MARK: - What each row shows

  static func lead(for install: Install, mode: Mode = .choose) -> Lead {
    guard mode == .choose else { return .none }
    switch install {
    case .inUse: return .radio(selected: true)
    case .ready, .downloading, .failed(.couldNotLoad, _): return .radio(selected: false)
    case .notDownloaded, .paused, .failed: return .download
    }
  }

  /// The right-hand control. Exhaustive over every install state in both modes. `leftovers`:
  /// files remain of a model that is not installed, so Remove a model offers to delete them.
  /// `upgrade`: a ready model's background upgrade, shown while choosing.
  static func right(
    for install: Install, mode: Mode = .choose, leftovers: Bool = false, upgrade: Upgrade? = nil
  ) -> Right {
    let right = ownRight(for: install, mode: mode)
    if mode == .choose, right == .nothing, install == .ready || install == .inUse,
      let upgrade
    {
      switch upgrade {
      case .downloading(let percent): return .progress(percent: percent)
      case .paused: return .button(.resume)
      }
    }
    guard mode == .remove, leftovers, right == .nothing else { return right }
    if case .downloading = install { return .nothing }
    return .button(.removeLeftovers)
  }

  private static func ownRight(for install: Install, mode: Mode) -> Right {
    switch (mode, install) {
    case (.choose, .ready), (.choose, .inUse): .nothing
    case (.choose, .downloading(let percent)): .progress(percent: percent)
    case (.choose, .notDownloaded): .button(.download)
    case (.choose, .paused): .button(.resume)
    case (.choose, .failed(.couldNotLoad, _)): .button(.tryAgain)
    case (.choose, .failed(_, let saved)): .button((saved ?? 0) > 0 ? .resume : .tryAgain)
    case (.remove, .ready), (.remove, .inUse), (.remove, .failed(.couldNotLoad, _)):
      .button(.remove)
    case (.remove, .paused(let percent)): percent > 0 ? .button(.remove) : .nothing
    case (.remove, .failed(_, let saved)): (saved ?? 0) > 0 ? .button(.remove) : .nothing
    case (.remove, .notDownloaded), (.remove, .downloading): .nothing
    }
  }

  /// What a press anywhere on the row does: the same step as the row's button, Use for a model
  /// on this Mac, nothing while it downloads (its stop button is separate). Nil for the model in
  /// use, whose press closes the list where the screen allows it. A background upgrade's control
  /// never takes the row's press: the row still picks, or closes.
  static func rowAction(for install: Install, mode: Mode = .choose, leftovers: Bool = false)
    -> Action?
  {
    if mode == .choose, install == .ready { return .use }
    if case .button(let action) = right(for: install, mode: mode, leftovers: leftovers) {
      return action
    }
    return nil
  }

  /// Whether some row needs the right-hand column.
  static func needsRight(_ items: [Item], mode: Mode = .choose) -> Bool {
    items.contains {
      right(for: $0.install, mode: mode, leftovers: $0.leftovers, upgrade: $0.upgrade) != .nothing
    }
  }

  /// The status line under a row's name, or nil when the strength shows. A download in progress
  /// says so at the right, so its line keeps the strength or a warning.
  static func status(
    for item: Item, mode: Mode, offersRemoveAModel: Bool = false
  ) -> Status? {
    if mode == .remove {
      if let usedBy = item.usedBy { return Status(text: usedBy, tone: .success) }
      switch item.install {
      case .inUse: return Status(text: String(localized: inUseText), tone: .success)
      case .notDownloaded:
        return Status(text: String(localized: notDownloadedText), tone: .plain)
      case .failed(let failure, let saved) where failure != .couldNotLoad && (saved ?? 0) == 0:
        return Status(text: String(localized: notDownloadedText), tone: .plain)
      case .downloading(let percent):
        return Status(text: downloadingText(percent), tone: .plain)
      default: break
      }
    }
    if case .doesNotKnow(let name) = item.warning {
      return Status(text: doesNotKnow(name), tone: .warning)
    }
    switch item.install {
    case .paused(let percent):
      return Status(
        text: String(
          localized: "Paused at \(percent)%",
          comment: "Speech model list: status of a paused download. %lld is a percentage."),
        tone: .plain)
    case .failed(let failure, let saved):
      return failureStatus(failure, saved: saved, offersRemoveAModel: offersRemoveAModel)
    case .ready, .inUse:
      if item.upgrade == .paused { return Status(text: upgradePausedText, tone: .plain) }
    default: break
    }
    if item.warning == .slowOnThisMac {
      return Status(
        text: String(
          localized: "Slower on this Mac",
          comment:
            "Speech model list: note under Cohere Large on a Mac where Cohere Small is suggested (8 GB of memory, or an M1 chip)."),
        tone: .warning)
    }
    return nil
  }

  /// Why a download stopped, in words.
  static func failureStatus(
    _ failure: Failure, saved: Int?, offersRemoveAModel: Bool = false
  ) -> Status {
    switch failure {
    case .noInternet:
      guard let saved, saved > 0 else {
        return Status(
          text: String(
            localized: "No internet connection.",
            comment: "Speech model list: a download stopped with no internet."),
          tone: .warning)
      }
      return Status(
        text: String(
          localized: "No internet connection. \(saved)% is saved.",
          comment:
            "Speech model list: a download stopped with no internet; part is kept. %lld is a percentage."
        ), tone: .warning)
    case .connectionLost:
      return Status(
        text: String(
          localized: "Connection lost. \(saved ?? 0)% is saved.",
          comment:
            "Speech model list: a download broke off; part is kept. %lld is a percentage."),
        tone: .warning)
    case .needsSpace(let bytes):
      let size = SpeechModelTable.sizeText(bytes: bytes)
      return Status(
        text: String(
          localized: "Needs \(size) more space.",
          comment:
            "Speech model list: a download stopped because the disk is full. %@ is a size, such as 0.4 GB."
        ), tone: .warning, offersRemoveAModel: offersRemoveAModel)
    case .enoughSpaceNow:
      return Status(
        text: String(
          localized: "There is enough space now.",
          comment:
            "Speech model list: after a full-disk stop, space was freed; Try Again will work."),
        tone: .plain)
    case .couldNotLoad:
      return Status(
        text: String(
          localized: "Speech model couldn't load.",
          comment:
            "Speech engine settings, speech model: the downloaded model could not be loaded after several tries; Try again starts another attempt."
        ), tone: .warning)
    }
  }

  static func doesNotKnow(_ languageName: String) -> String {
    String(
      localized: "Does not know \(languageName)",
      comment:
        "Speech model list: warning under a model that cannot transcribe the chosen language. %@ is a language name, such as Greek."
    )
  }

  /// 2.6.3's words for the paused background Ultra download, under the Parakeet row.
  static var upgradePausedText: String {
    String(
      localized: "Download paused. Resume anytime.",
      comment: "Speech model list: under Parakeet while its background Ultra download is paused.")
  }

  static func downloadingText(_ percent: Int) -> String {
    String(
      localized: "Downloading \(percent)%",
      comment: "Speech model list: status while a model downloads. %lld is a percentage.")
  }

  static let inUseText = LocalizedStringResource(
    "In use", comment: "Speech model list: beside the model dictation uses now.")
  /// #5414: the file's model in Transcribe a File's list, where "In use" would read as
  /// dictation's.
  static let selectedText = LocalizedStringResource(
    "Selected", comment: "Transcribe a File, model list: beside the model chosen for this file.")
  static let notDownloadedText = LocalizedStringResource(
    "Not downloaded", comment: "Speech model list: status of a model that is not on this Mac.")
  static let removeAModelText = LocalizedStringResource(
    "Remove a model",
    comment: "Speech model list: link under the list, and the list's title while removing.")

  /// The columns a mode shows: every value column to choose, the size alone to remove.
  static func columns(_ mode: Mode) -> [SpeechModelTable.Column] {
    mode == .choose ? SpeechModelTable.Column.allCases : [.size]
  }

  /// What VoiceOver reads as a row's value after its name: its line (status or strength), its
  /// values with their headings, its state, then what a press does. All in the value, not the
  /// hint, because people can turn hints off. `closesOnPress`: the row in use closes the list.
  static func accessibilityValue(
    for item: Item, mode: Mode, time: SpeechModelTable.TimeColumn,
    offersRemoveAModel: Bool = false, closesOnPress: Bool = false
  ) -> String {
    var parts: [String] = []
    let line = status(for: item, mode: mode, offersRemoveAModel: offersRemoveAModel)
    parts.append(line?.text ?? String(localized: item.row.strength))
    parts += SpeechModelTable.spoken(item.cells, columns: columns(mode), time: time)
    if mode == .choose {
      switch item.install {
      case .inUse: parts.append(String(localized: time.pickedText))
      case .notDownloaded: parts.append(String(localized: notDownloadedText))
      case .downloading(let percent): parts.append(downloadingText(percent))
      case .ready, .paused, .failed: break
      }
      if case .downloading(let percent)? = item.upgrade,
        item.install == .ready || item.install == .inUse
      {
        parts.append(downloadingText(percent))
      }
    }
    if let action = rowAction(for: item.install, mode: mode, leftovers: item.leftovers) {
      parts.append(String(localized: action.title))
    } else if item.install == .inUse, closesOnPress {
      parts.append(SpeechModelPage.Copy.close)
    }
    return parts.joined(separator: ", ")
  }

  // MARK: - Layout

  /// Column sizes, by value, so a test checks them at any width. The name column and the three
  /// value columns share the room left after the radio, the icon and the right-hand column in
  /// fixed parts, so the columns spread evenly at every width.
  enum Layout {
    static let radioWidth: CGFloat = 22
    /// `SettingsRowIcon`'s frame.
    static let iconWidth: CGFloat = 26
    static let gap: CGFloat = DesignSpacing.xl
    /// The right-hand column: fits "Télécharger et utiliser" and "Wird heruntergeladen: 100 %"
    /// with the stop button.
    static let rightWidth: CGFloat = 210
    /// The name column's part of the shared room, up to `maximumName`: past that a wider
    /// window widens the value columns, so no wide gap opens between the names and the numbers.
    static let nameShare: CGFloat = 0.38
    static let maximumName: CGFloat = 300
    /// The width used before the list is measured: the narrowest window's, so a first pass
    /// never draws wider than the card.
    static let unmeasuredWidth: CGFloat = 460
    /// The narrowest the name column and each value column may get. The icon shows, and the
    /// right-hand control stays beside the values, only while both keep these widths: the
    /// longest model name and the longest word under it in English, German, Spanish and French
    /// fit `minimumName`, and the longest heading word ("Languages") fits `minimumValue`.
    static let minimumName: CGFloat = 120
    static let minimumValue: CGFloat = 72
    static let minimumRowHeight: CGFloat = 60
    /// #5509: the language list a model's count opens: its text width and its height, after
    /// which it scrolls. The widest row, in German, is 257 pt wide at 14 pt; a longer name wraps.
    static let languageListWidth: CGFloat = 276
    static let languageListHeight: CGFloat = 280
    static let barHeight: CGFloat = 4
    static let timeBarHeight: CGFloat = 8
    /// The room under a row whose control goes below it: a medium button, or the progress text and bar.
    static let belowHeight: CGFloat = 34
    /// Remove a model: a row with nothing to remove is dimmed.
    static let dimmedOpacity: CGFloat = 0.55

    struct Columns: Equatable {
      var showsIcon: Bool
      /// The radio's left edge to the name's left edge.
      var lead: CGFloat
      var name: CGFloat
      /// Each value column; the time column too, unless `timeBar` widens it.
      var value: CGFloat
      /// The right-hand column beside the values; 0 when no row needs it, or when it goes under
      /// the row.
      var right: CGFloat
      /// The right-hand control sits under the row's columns.
      var rightBelow: Bool
      /// The bar beside the time; 0 where the list shows none. The time column is this much
      /// wider than `value`.
      var timeBar: CGFloat = 0

      func width(of column: SpeechModelTable.Column) -> CGFloat {
        switch column {
        case .time: value + timeBar
        case .languages, .size: value
        }
      }
    }

    /// #5613: Transcribe a File compares its times with bars, where the values keep this much
    /// each and a bar is at least this long. A narrower list shows the numbers alone.
    static let valueBesideBar: CGFloat = 112
    static let minimumTimeBar: CGFloat = 90

    /// The icon and the right-hand column are decided apart, each by the room it leaves: the
    /// icon first (the control can go under the row, the icon cannot), then the control
    /// beside the values when it still leaves the columns their minimums. Remove a model keeps
    /// the same grid, so names and sizes stay where they were.
    static func columns(forListWidth listWidth: CGFloat, needsRight: Bool, timeBars: Bool = false)
      -> Columns
    {
      let width = listWidth > 0 ? listWidth : unmeasuredWidth
      let showsIcon = split(width, icon: true, right: false).fits
      let rightBeside = needsRight && split(width, icon: showsIcon, right: true).fits
      let parts = split(width, icon: showsIcon, right: rightBeside)
      let count = CGFloat(SpeechModelTable.Column.allCases.count)
      let bar = timeBars ? (parts.value - valueBesideBar) * count : 0
      let showsBar = bar >= minimumTimeBar
      return Columns(
        showsIcon: showsIcon, lead: parts.lead, name: parts.name,
        value: showsBar ? valueBesideBar : parts.value,
        right: rightBeside ? rightWidth : 0, rightBelow: needsRight && !rightBeside,
        timeBar: showsBar ? bar : 0)
    }

    /// How much of its track each timed row's bar fills. The slowest stops short of the end,
    /// so that no bar reads as a finished one.
    static func barShares(_ items: [Item], time: SpeechModelTable.TimeColumn)
      -> [SpeechModelID: Double]
    {
      let seconds = items.filter { $0.cells[.time] != nil }
        .map { ($0.row.model, time.seconds($0.row)) }
      guard let slowest = seconds.map(\.1).max(), slowest > 0 else { return [:] }
      return Dictionary(uniqueKeysWithValues: seconds.map { ($0.0, $0.1 / slowest * 0.88) })
    }

    private static func split(_ width: CGFloat, icon: Bool, right: Bool)
      -> (lead: CGFloat, name: CGFloat, value: CGFloat, fits: Bool)
    {
      let lead = radioWidth + gap + (icon ? iconWidth + gap : 0)
      let inner = width - 2 * SettingsLayout.rowPaddingH
      let shared = max(inner - lead - gap - (right ? rightWidth + gap : 0), 0)
      let name = min(shared * nameShare, maximumName).rounded(.down)
      let count = CGFloat(SpeechModelTable.Column.allCases.count)
      let value = ((shared - name) / count).rounded(.down)
      return (lead, name, value, name >= minimumName && value >= minimumValue)
    }
  }
}

/// A table row's Settings Map place, when its caller gives one.
struct SpeechModelRowRegistration: ViewModifier {
  let id: SettingsMapID?

  func body(content: Content) -> some View {
    if let id {
      content.settingsMapRegistration(id)
    } else {
      content
    }
  }
}
