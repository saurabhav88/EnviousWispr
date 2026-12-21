import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprModelDelivery
import EnviousWisprPipeline
import Foundation

/// #5414: every decision on Dictation Settings > Speech model and on EnviousMeet > Transcription's
/// model card, as plain values. The views (`SpeechModelCard` in `SpeechEngineSettingsView` and
/// `MeetingTranscriptEngineCard`) only draw them and run the step a press returns. Approved design: `final-settings/lab3.js` (`picker`, `nextMsg`, `noteMsg`, `stat`,
/// `act`, `dlg`, `get`).
///
/// Never shows anything about repeated words.
enum SpeechModelPage {
  typealias Install = SpeechModelChoice.Install

  /// Whose model the card picks. The rules are the same; the words about what happens without a
  /// model, the Time column and the boxes' sentences differ.
  enum Place: Sendable, Equatable { case dictation, meetings }

  /// What the page knows about the models at one moment.
  struct Facts {
    var place: Place = .dictation
    /// The models the list shows, in list order, with the Parakeet model it presents.
    var rows: [SpeechModelTable.Row]
    /// The saved pick (`settings.selectedSpeechModel`, or the meetings' own).
    var selected: SpeechModelID
    /// Where each model stands on this Mac. A missing entry is "not downloaded".
    var installs: [SpeechModelID: Install] = [:]
    /// The bytes a stopped download of each model holds on disk: what its Remove frees.
    var savedBytes: [SpeechModelID: Int64] = [:]
    /// Models whose install fact has not settled yet. The selected one counts as in use while
    /// it is unknown, so the card does not flash "No model in use" at launch.
    var unknown: Set<SpeechModelID> = []
    /// The locked dictation language (base code), nil on Automatic.
    var language: String? = nil
    /// The locked language's name, already translated, for a sentence.
    var languageName: String = ""
    /// The model a "Download & use" holds until it loads (`EngineCoordinator.heldPick`).
    var heldPick: SpeechModelID? = nil
    /// The last "Download & use anyway", kept while its download is paused or failed.
    var acceptedAnyway: EngineCoordinator.AcceptedAnyway? = nil
    /// The model last pressed with Download & use, Resume or Try Again on this page. Only for
    /// the "next" line of a pick whose download paused or failed (the coordinator drops those).
    var lastDownloadPick: SpeechModelID? = nil
    /// A held pick that finished but does not know the language chosen since.
    var languageNote: SpeechModelID? = nil
    /// Cohere Small is suggested over Large on this Mac (`SetupAdvice.suggestsCohereSmall`), for
    /// "Slower on this Mac" under Cohere Large.
    var suggestsSmall: Bool = false
    /// The model EnviousMeet transcribes with.
    var meetingModel: SpeechModelID? = nil
    /// The model dictation uses, for the meetings' card.
    var dictationModel: SpeechModelID? = nil
    /// Models whose files remain on this Mac without an install: Remove a model offers to
    /// delete them (`SpeechModelLibrary.leftovers`).
    var leftovers: Set<SpeechModelID> = []
    /// Models whose row says they could not load while an older copy still serves (Parakeet v3
    /// during a blocked Ultra upgrade): still in use.
    var stillServes: Set<SpeechModelID> = []
    /// Parakeet's background Ultra download while v3 serves (`SpeechModelPage.liveUpgrade`).
    var upgrade: SpeechModelChoice.Upgrade? = nil

    func row(_ model: SpeechModelID) -> SpeechModelTable.Row {
      rows.first { $0.model == model } ?? SpeechModelTable.row(for: model)
    }

    func name(_ model: SpeechModelID) -> String { row(model).name }

    func install(_ model: SpeechModelID) -> Install { installs[model] ?? .notDownloaded }

    /// The model dictation uses now, or nil when the saved pick's files are gone.
    var inUse: SpeechModelID? {
      install(selected) == .ready || unknown.contains(selected) || stillServes.contains(selected)
        ? selected : nil
    }

    var isLive: Bool { inUse != nil }

    /// Whether `model` can write the chosen language. Automatic is always yes.
    func knows(_ model: SpeechModelID) -> Bool {
      guard let language else { return true }
      return LanguageLockOptions.knows(model, language)
    }

    /// Whether `model` will be used once ready: it knows the language, or the person accepted
    /// "Download & use anyway" for this exact language.
    func will(_ model: SpeechModelID) -> Bool {
      if knows(model) { return true }
      return acceptedAnyway?.model == model && acceptedAnyway?.language == language
    }

    /// The pick the "next" line is about: a held pick that is not ready yet, or this page's
    /// last download pick whose download paused or failed.
    var pending: SpeechModelID? {
      if let held = heldPick, held != inUse, install(held) != .ready {
        return held
      }
      if let last = lastDownloadPick, last != inUse {
        switch install(last) {
        case .paused, .failed: return last
        default: break
        }
      }
      return nil
    }
  }

  enum Tone: Sendable, Equatable { case plain, warning }

  // MARK: - Closed card

  struct Card: Equatable {
    /// nil: no model in use.
    let model: SpeechModelID?
    let icon: String
    let title: String
    let line: String
    let lineTone: Tone
    /// A second line under the strength, such as "Does not know Hindi".
    let warning: String?
    /// "Change", or "Choose" with no model in use.
    let button: String
  }

  static func card(_ facts: Facts) -> Card {
    guard let model = facts.inUse else {
      if facts.place == .meetings {
        return Card(
          model: nil, icon: "waveform", title: Copy.noModelInUse,
          line: MeetingCopy.chooseForTranscripts, lineTone: .warning, warning: nil,
          button: Copy.choose)
      }
      let downloading: Bool = {
        guard let pending = facts.pending, case .downloading = facts.install(pending) else {
          return false
        }
        return true
      }()
      return Card(
        model: nil, icon: "waveform", title: Copy.noModelInUse,
        line: downloading ? Copy.offForNow : Copy.offUntilChoose, lineTone: .warning,
        warning: nil, button: Copy.choose)
    }
    let row = facts.row(model)
    return Card(
      model: model, icon: row.icon, title: row.name, line: String(localized: row.strength),
      lineTone: .plain,
      warning: facts.knows(model) ? nil : SpeechModelChoice.doesNotKnow(facts.languageName),
      button: Copy.change)
  }

  // MARK: - The "next" line under the closed card

  struct NextLine: Equatable {
    let text: String
    /// The part of the text in the warning colour (a download's failure reason), or nil.
    let warning: String?
    /// A download's percent, for the bar under the line.
    let progress: Int?
  }

  /// The tail after a pick's status (`nextMsg`). Empty when nothing more needs saying.
  static func nextMessage(_ pick: SpeechModelID, _ facts: Facts) -> String {
    let use = facts.inUse.map(facts.name)
    if facts.place == .meetings {
      guard let use else { return "" }
      guard facts.will(pick) else { return Copy.doesNotKnowStaysInUse(facts.languageName, use) }
      guard case .downloading = facts.install(pick) else { return Copy.staysInUse(use) }
      return MeetingCopy.staysInUseUntilThen(use)
    }
    guard facts.will(pick) else {
      if let use { return Copy.doesNotKnowStaysInUse(facts.languageName, use) }
      return Copy.doesNotKnowStaysOff(facts.languageName)
    }
    guard case .downloading = facts.install(pick) else { return "" }
    if let use { return Copy.staysInUseUntilReady(use) }
    return Copy.startsWhenReady
  }

  static func nextLine(_ facts: Facts) -> NextLine? {
    if let pick = facts.pending {
      let name = facts.name(pick)
      let tail = nextMessage(pick, facts)
      switch facts.install(pick) {
      case .downloading(let percent):
        return NextLine(
          text: join(Copy.isDownloading(name, percent), tail), warning: nil, progress: percent)
      case .paused(let percent):
        return NextLine(
          text: join(Copy.isPausedAt(name, percent), tail), warning: nil, progress: nil)
      case .failed(let failure, let saved):
        let reason = SpeechModelChoice.failureStatus(failure, saved: saved).text
        return NextLine(
          text: join(Copy.didNotDownload(name), reason, tail), warning: reason, progress: nil)
      case .ready, .inUse, .notDownloaded:
        break
      }
    }
    return languageNote(facts).map { NextLine(text: $0, warning: nil, progress: nil) }
  }

  /// "{M} is ready, but it does not know {lang}. …" (`noteMsg`), while that is still true.
  static func languageNote(_ facts: Facts) -> String? {
    guard let model = facts.languageNote, model != facts.inUse, facts.install(model) == .ready,
      !facts.knows(model)
    else { return nil }
    let tail =
      facts.inUse.map { Copy.staysInUse(facts.name($0)) }
      ?? (facts.place == .meetings ? "" : Copy.dictationIsOff)
    return join(Copy.readyButDoesNotKnow(facts.name(model), facts.languageName), tail)
  }

  private static func join(_ parts: String...) -> String {
    parts.filter { !$0.isEmpty }.joined(separator: " ")
  }

  // MARK: - The open list

  struct ListTop: Equatable {
    let title: String
    let subtitle: String
    let subtitleTone: Tone
    /// "Close", or "Back" in remove mode.
    let button: String
    /// #5508: Cohere's language limit, its own line under the subtitle (see `listTop`).
    var coverage: String? = nil
  }

  /// The list's top. #5508: in the dictation choose list, with Automatic set and a Cohere model
  /// offered, the counted coverage sentence rides on every branch as its own line, so it never
  /// competes with a row's Recommended or warning label or with a download's status.
  static func listTop(_ facts: Facts, mode: SpeechModelChoice.Mode) -> ListTop {
    var top = baseListTop(facts, mode: mode)
    if mode == .choose, facts.place == .dictation, facts.language == nil,
      let sentence = facts.rows.lazy.compactMap({
        DictationLanguageModels.automaticCoverageSentence(for: $0.model)
      }).first
    {
      top.coverage = sentence
    }
    return top
  }

  private static func baseListTop(_ facts: Facts, mode: SpeechModelChoice.Mode) -> ListTop {
    if mode == .remove {
      return ListTop(
        title: String(localized: SpeechModelChoice.removeAModelText),
        subtitle: spaceNeeded(facts) ?? Copy.downloadAgainLater, subtitleTone: .plain,
        button: Copy.back)
    }
    let close = Copy.close
    if let pick = facts.pending {
      let name = facts.name(pick)
      let tail = nextMessage(pick, facts)
      switch facts.install(pick) {
      case .downloading:
        return ListTop(
          title: Copy.chooseAModel, subtitle: join(Copy.isDownloadingShort(name), tail),
          subtitleTone: .plain, button: close)
      case .paused where !tail.isEmpty:
        return ListTop(
          title: Copy.chooseAModel, subtitle: join(Copy.isPausedShort(name), tail),
          subtitleTone: .plain, button: close)
      case .failed where !tail.isEmpty:
        return ListTop(
          title: Copy.chooseAModel, subtitle: join(Copy.didNotDownload(name), tail),
          subtitleTone: .plain, button: close)
      default: break
      }
    }
    if let note = languageNote(facts) {
      return ListTop(title: Copy.chooseAModel, subtitle: note, subtitleTone: .plain, button: close)
    }
    if facts.isLive {
      return ListTop(
        title: Copy.chooseAModel, subtitle: Copy.allRunOnYourMac, subtitleTone: .plain,
        button: close)
    }
    return ListTop(
      title: Copy.chooseAModel,
      subtitle: facts.place == .meetings
        ? MeetingCopy.noModelChooseOne : join(Copy.noModelInUseSentence, Copy.offUntilChoose),
      subtitleTone: .warning, button: close)
  }

  /// "{M} needs {X} more space." in remove mode, after a full-disk stop of a model that will be
  /// used.
  static func spaceNeeded(_ facts: Facts) -> String? {
    for row in facts.rows {
      if case .failed(.needsSpace(let bytes), _) = facts.install(row.model), facts.will(row.model),
        bytes > 0
      {
        return Copy.needsMoreSpace(row.name, SpeechModelTable.sizeText(bytes: bytes))
      }
    }
    return nil
  }

  /// The list rows. The model in use is the selected row; a warning replaces the strength; a
  /// model that does not know the language shows no time.
  static func items(_ facts: Facts, mode: SpeechModelChoice.Mode) -> [SpeechModelChoice.Item] {
    let knowing = Set(facts.rows.map(\.model).filter(facts.knows))
    let cells = SpeechModelTable.cells(facts.rows, time: time(facts), timed: knowing)
    return facts.rows.map { row in
      var install = facts.install(row.model)
      if row.model == facts.inUse, install == .ready || facts.unknown.contains(row.model) {
        install = .inUse
      }
      return SpeechModelChoice.Item(
        row: row, install: install, warning: warning(row.model, install, facts),
        cells: cells[row.model] ?? [:],
        usedBy: mode == .remove ? usedBy(row.model, facts) : nil,
        leftovers: mode == .remove && facts.leftovers.contains(row.model),
        upgrade: mode == .choose && row.model == .parakeet ? facts.upgrade : nil)
    }
  }

  /// The time column: the wait after speaking for dictation (with the dictation language set, or
  /// on Automatic), a one-hour meeting for EnviousMeet.
  static func time(_ facts: Facts) -> SpeechModelTable.TimeColumn {
    facts.place == .meetings ? .meeting : .wait(languageSet: facts.language != nil)
  }

  /// "Dictation, EnviousMeet": who uses a model on this Mac, for the meetings' Remove mode.
  static func usedBy(_ model: SpeechModelID, _ facts: Facts) -> String? {
    guard facts.place == .meetings, facts.install(model) == .ready else { return nil }
    var users: [String] = []
    if model == facts.dictationModel { users.append(MeetingCopy.dictation) }
    if model == facts.selected { users.append(MeetingCopy.enviousMeet) }
    return users.isEmpty ? nil : ListFormatter.localizedString(byJoining: users)
  }

  /// "Dictation uses {M}. …" on the meetings' card while a model is in use there. `dictation`:
  /// `MeetingTranscriptEngineRowModel.engineMismatch`.
  static func twoModelsNote(dictation: SpeechModelID?, _ facts: Facts) -> String? {
    guard facts.isLive, let dictation else { return nil }
    return MeetingCopy.twoModels(facts.name(dictation))
  }

  /// "Does not know {lang}" for a model that cannot write the language (a paused or failed
  /// download that will be used anyway keeps its own status), else "Slower on this Mac" for
  /// Cohere Large where Small is suggested.
  static func warning(
    _ model: SpeechModelID, _ install: Install, _ facts: Facts
  ) -> SpeechModelChoice.Warning? {
    let stopped: Bool =
      switch install {
      case .paused, .failed: true
      default: false
      }
    if !facts.knows(model), !(stopped && facts.will(model)) {
      return .doesNotKnow(languageName: facts.languageName)
    }
    if model == .cohereLarge, facts.suggestsSmall { return .slowOnThisMac }
    return nil
  }

  struct Footer: Equatable {
    let text: String
    let offersRemove: Bool
  }

  /// Whether anything can be removed: a model on this Mac, the saved part of a stopped
  /// download, or files a stopped removal left. A full disk with only a saved part must leave a
  /// way to free it.
  static func canRemove(_ facts: Facts) -> Bool {
    facts.rows.contains {
      if facts.leftovers.contains($0.model) { return true }
      switch facts.install($0.model) {
      case .ready, .failed(.couldNotLoad, _): return true
      case .paused(let percent): return percent > 0
      case .failed(_, let saved): return (saved ?? 0) > 0
      case .notDownloaded, .downloading, .inUse: return false
      }
    }
  }

  /// "{X} used on this Mac" (every model on this Mac) with "Remove a model", or
  /// "No models on this Mac".
  static func footer(_ facts: Facts) -> Footer {
    let ready = facts.rows.filter {
      facts.install($0.model) == .ready
        || facts.install($0.model) == .failed(.couldNotLoad, saved: nil)
    }
    let bytes = ready.reduce(Int64(0)) { $0 + $1.downloadBytes }
    guard bytes > 0 else {
      return Footer(text: Copy.noModelsOnMac, offersRemove: canRemove(facts))
    }
    return Footer(
      text: Copy.usedOnThisMac(SpeechModelTable.sizeText(bytes: bytes)), offersRemove: true)
  }

  // MARK: - The page around the card

  /// How the page around the card (Dictation Settings > Engine, EnviousMeet > Transcription)
  /// scrolls when the card opens, closes or changes mode (`SpeechModelCardScroll`).
  enum PageScroll: Equatable {
    /// The page stays where it is: the card grows or shrinks below its own top, which the
    /// person just pressed, so the rows never move after they can be pressed.
    case stay
    /// The least scroll that shows the section heading; none when it is already in view.
    case revealHeading
    /// The least scroll that shows the heading, its "next recording" note and the closed card;
    /// none when they are already in view.
    case revealSection
  }

  /// `fromCard`: the card's own Change, Close, Escape, Remove a model or Back opened it, so its
  /// top is in view. Otherwise (a History link, the language window's model list) the page may
  /// be anywhere.
  static func pageScroll(to shown: SpeechModelCard.Shown, fromCard: Bool) -> PageScroll {
    switch shown {
    case .closed: .revealSection
    case .open: fromCard ? .stay : .revealHeading
    }
  }

  // MARK: - Presses

  /// What a press does.
  enum Step: Equatable {
    /// Ask first.
    case ask(Dialog)
    /// Save `model` as the pick now (it is on this Mac).
    case use(SpeechModelID)
    /// Save `model` and set the language to Automatic in the same step ("Switch anyway").
    case useWithAutomatic(SpeechModelID)
    /// Hold `model` until its download lands; `anyway` is the language it may drop.
    case download(SpeechModelID, anyway: String?)
    case pause(SpeechModelID)
    /// Parakeet's background Ultra download: pause it, or resume it (v3 keeps serving).
    case pauseUpgrade
    case resumeUpgrade
    case remove(SpeechModelID)
    /// Delete the files a stopped removal or download left; nothing is installed, so no box.
    case removeLeftovers(SpeechModelID)
    /// Parakeet's Try Again after it stopped loading: a new round of tries, loaded now.
    case retryLoad(SpeechModelID)
    /// The press on the model in use: the list closes.
    case close
  }

  /// A row's button (or a press on the row).
  static func press(_ action: SpeechModelChoice.Action, on model: SpeechModelID, _ facts: Facts)
    -> Step
  {
    switch action {
    case .use:
      return facts.knows(model) ? .use(model) : .ask(.language(languageDialog(model, facts)))
    case .tryAgain where facts.install(model) == .failed(.couldNotLoad, saved: nil):
      return .retryLoad(model)
    case .pause where model == .parakeet && isUpgrading(facts):
      return .pauseUpgrade
    case .resume where model == .parakeet && facts.upgrade == .paused:
      return .resumeUpgrade
    case .download, .resume, .tryAgain:
      return downloadPress(model, facts)
    case .pause:
      return .pause(model)
    case .remove:
      return .ask(.remove(removeDialog(model, facts)))
    case .removeLeftovers:
      return .removeLeftovers(model)
    }
  }

  /// Whether the Parakeet row's control is its background Ultra download.
  private static func isUpgrading(_ facts: Facts) -> Bool {
    if case .downloading? = facts.upgrade { return true }
    return false
  }

  /// Download & use, Resume and Try Again (`get`). The language check comes before any disk or
  /// network error; Resume, and Try Again with part saved, never ask.
  static func downloadPress(_ model: SpeechModelID, _ facts: Facts) -> Step {
    let freshStart: Bool =
      switch facts.install(model) {
      case .notDownloaded: true
      case .failed(_, let saved): (saved ?? 0) == 0
      default: false
      }
    if freshStart, !facts.will(model) {
      return .ask(.language(languageDialog(model, facts)))
    }
    return .download(model, anyway: facts.will(model) && !facts.knows(model) ? facts.language : nil)
  }

  /// The language dialog's first button.
  static func acceptAnyway(_ model: SpeechModelID, _ facts: Facts) -> Step {
    facts.install(model) == .ready
      ? .useWithAutomatic(model) : .download(model, anyway: facts.language)
  }

  // MARK: - Dialogs

  enum Dialog: Equatable, Identifiable {
    case language(LanguageDialog)
    case remove(RemoveDialog)

    var id: String {
      switch self {
      case .language(let d): "lk:\(d.model.rawValue)"
      case .remove(let d): "rm:\(d.model.rawValue)"
      }
    }

    var title: String {
      switch self {
      case .language(let d): d.title
      case .remove(let d): d.title
      }
    }

    var message: String {
      switch self {
      case .language(let d): d.message
      case .remove(let d): d.message
      }
    }
  }

  /// "{M} does not know {Lang}": before Use or Download & use on a model that cannot write the
  /// chosen language.
  struct LanguageDialog: Equatable {
    let model: SpeechModelID
    let title: String
    let message: String
    let accept: String
    /// "Keep {use}", "Use {other}" (meetings), or "Cancel" with no model in use.
    var keep: String
    /// The model `keep` switches to, or nil when it changes nothing.
    var keepUses: SpeechModelID? = nil
  }

  static func languageDialog(_ model: SpeechModelID, _ facts: Facts) -> LanguageDialog {
    let name = facts.name(model)
    let lang = facts.languageName
    let installed = facts.install(model) == .ready
    if facts.place == .meetings { return meetingLanguageDialog(model, installed: installed, facts) }
    let message: String
    if installed {
      message = Copy.ifYouSwitch(lang)
    } else if let use = facts.inUse {
      message = Copy.whenReadyReplaces(name, facts.name(use), lang)
    } else {
      message = Copy.whenReadyStarts(name, lang)
    }
    return LanguageDialog(
      model: model, title: Copy.doesNotKnowTitle(name, lang), message: message,
      accept: installed ? Copy.switchAnyway : Copy.downloadAnyway,
      keep: facts.inUse.map { Copy.keep(facts.name($0)) } ?? Copy.cancel)
  }

  /// The meetings' box: the second button keeps the meetings' model when it is here and knows the
  /// language, else offers the first model here that does, else is Cancel.
  private static func meetingLanguageDialog(
    _ model: SpeechModelID, installed: Bool, _ facts: Facts
  ) -> LanguageDialog {
    var dialog = LanguageDialog(
      model: model, title: Copy.doesNotKnowTitle(facts.name(model), facts.languageName),
      message: MeetingCopy.transcriptsWrong(facts.languageName),
      accept: installed ? Copy.useAnyway : Copy.downloadAnyway, keep: Copy.cancel)
    if let use = facts.inUse, facts.knows(use) {
      dialog.keep = Copy.keep(facts.name(use))
    } else if let other = facts.rows.map(\.model).first(where: {
      facts.install($0) == .ready && facts.knows($0)
    }) {
      dialog.keep = Copy.use(facts.name(other))
      dialog.keepUses = other
    }
    return dialog
  }

  /// "Remove {M}?".
  struct RemoveDialog: Equatable {
    let model: SpeechModelID
    let title: String
    let message: String
  }

  static func removeDialog(_ model: SpeechModelID, _ facts: Facts) -> RemoveDialog {
    let row = facts.row(model)
    let others = facts.rows.contains { $0.model != model && facts.install($0.model) == .ready }
    var lines: [String] = []
    let bytes: Int64 =
      switch facts.install(model) {
      case .ready: row.downloadBytes
      default: facts.savedBytes[model] ?? 0
      }
    if facts.place == .meetings {
      lines.append(Copy.frees(SpeechModelTable.sizeText(bytes: bytes)))
      if facts.install(model) == .ready {
        if model == facts.dictationModel { lines.append(MeetingCopy.dictationUsesIt) }
        if model == facts.selected {
          lines.append(others ? MeetingCopy.meetingsUseAnother : MeetingCopy.meetingsGetNothing)
        }
      }
      return RemoveDialog(
        model: model, title: Copy.removeTitle(row.name), message: lines.joined(separator: " "))
    }
    if model == facts.inUse {
      lines.append(others ? Copy.untilChooseOrDownload : Copy.untilDownload)
    } else {
      lines.append(Copy.frees(SpeechModelTable.sizeText(bytes: bytes)))
    }
    if model == facts.meetingModel, !others {
      lines.append(Copy.meetingsUntilDownload)
    }
    return RemoveDialog(
      model: model, title: Copy.removeTitle(row.name),
      message: lines.joined(separator: " "))
  }

  // MARK: - Faster Transcription

  struct FasterTranscription: Equatable {
    let short: String
    let isEnabled: Bool
  }

  /// The row's short line and whether its switch works. Cohere transcribes after the recording
  /// only; Whisper needs a set language; Parakeet and Whisper keep today's lines.
  static func fasterTranscription(model: SpeechModelID, name: String, languageSet: Bool)
    -> FasterTranscription
  {
    switch model {
    case .cohereLarge, .cohereSmall:
      FasterTranscription(short: Copy.notAvailableWith(name), isEnabled: false)
    case .parakeet:
      FasterTranscription(
        short: String(localized: DictationSettingsCopy.Engine.fasterFastShort), isEnabled: true)
    case .whisper:
      FasterTranscription(
        short: String(localized: DictationSettingsCopy.Engine.fasterMultilingualShort),
        isEnabled: languageSet)
    }
  }

  // MARK: - Facts from the delivery states

  /// A delivery state as a list row's install. `savedPercent` is what a stopped download left on
  /// disk (`ModelDeliveryHome.savedPart`); `DeliveryState` carries none once stopped.
  static func install(
    installed: Bool?, removing: Bool, delivery: DeliveryState, savedPercent: Int?,
    freeBytes: Int64?
  ) -> Install {
    if removing { return .notDownloaded }
    if installed == true { return .ready }
    switch delivery {
    case .downloading(let fraction, _, _):
      return .downloading(percent: percent(fraction))
    case .preparing:
      return .downloading(percent: savedPercent ?? 0)
    case .verifying:
      return .downloading(percent: 100)
    case .cancelled(let resumable):
      return .paused(percent: resumable ? savedPercent ?? 0 : 0)
    case .failed(let failure):
      return .failed(self.failure(failure, freeBytes: freeBytes), saved: savedPercent)
    case .notReady, .admitted:
      // After a relaunch the state is fresh and the saved part is only on disk.
      if installed == false, let savedPercent { return .paused(percent: savedPercent) }
      return .notDownloaded
    }
  }

  /// Parakeet's. An older Parakeet that failed to load is still on disk, so `installed` stays true
  /// while its replacement arrives: that transfer, or its failure, is what the row shows.
  /// `needsRetry` (`ModelDeliveryHome.parakeetNeedsExplicitRetry`): the model on this Mac
  /// stopped loading after its tries, so the row says so and offers Try Again (#3546 row T).
  /// With nothing on this Mac the row offers Download & use instead, which grants a new round
  /// of tries too.
  static func install(
    parakeetInstalled installed: Bool?, olderRejected: Bool, needsRetry: Bool = false,
    removing: Bool, delivery: DeliveryState, savedPercent: Int?, freeBytes: Int64?
  ) -> Install {
    if needsRetry, installed == true, !removing { return .failed(.couldNotLoad, saved: nil) }
    let replacing =
      switch delivery {
      case .downloading, .preparing, .verifying, .cancelled, .failed: olderRejected
      case .notReady, .admitted: false
      }
    return install(
      installed: replacing ? false : installed, removing: removing, delivery: delivery,
      savedPercent: savedPercent, freeBytes: freeBytes)
  }

  /// Whisper's setup state as a list row's install.
  static func install(
    whisper state: WhisperSetupState, failure: DeliveryFailure?, removing: Bool,
    savedPercent: Int?, freeBytes: Int64?
  ) -> Install {
    if removing { return .notDownloaded }
    switch state {
    case .ready: return .ready
    case .checking, .notDownloaded: return .notDownloaded
    case .downloading(let progress, _): return .downloading(percent: percent(progress))
    case .paused: return .paused(percent: savedPercent ?? 0)
    case .error:
      return .failed(
        failure.map { self.failure($0, freeBytes: freeBytes) } ?? .connectionLost,
        saved: savedPercent)
    }
  }

  /// A delivery failure as the reason the list states. A full disk says how much more space;
  /// a network that never answered is "No internet connection"; anything else is a lost
  /// connection.
  static func failure(_ failure: DeliveryFailure, freeBytes: Int64?) -> SpeechModelChoice.Failure {
    switch failure.reason {
    case .insufficientDisk:
      // A disk that filled while writing carries no requirement: ask to try again, which
      // measures it.
      if let required = failure.requiredBytes, let freeBytes, required > freeBytes {
        .needsSpace(bytes: required - freeBytes)
      } else {
        .enoughSpaceNow
      }
    case .sourceUnreachable, .sourceTimeout: .noInternet
    case .source5xx, .source4xx, .integrityMismatch, .permissionDenied, .cacheRepairFailed,
      .cancelled, .unknown:
      .connectionLost
    }
  }

  static func percent(_ fraction: Double) -> Int {
    Int((min(max(fraction, 0), 1) * 100).rounded(.down))
  }
}

// MARK: - Words

extension SpeechModelPage {
  enum Copy {
    static let noModelInUse = String(
      localized: "No model in use",
      comment: "Dictation Settings, Engine: model card title when dictation has no usable model.")
    static let noModelInUseSentence = String(
      localized: "No model in use.",
      comment:
        "Dictation Settings, Engine: open model list, first sentence of the line under the title when no model is usable."
    )
    static let offUntilChoose = String(
      localized: "Dictation is off until you choose a model.",
      comment: "Dictation Settings, Engine: model card when no model is usable.")
    static let offForNow = String(
      localized: "Dictation is off for now.",
      comment: "Dictation Settings, Engine: model card while the first model downloads.")
    static let dictationIsOff = String(
      localized: "Dictation is off.",
      comment:
        "Dictation Settings, Engine: model card note: a finished model cannot transcribe the language and no other model is in use."
    )
    static let choose = String(
      localized: "Choose",
      comment:
        "Dictation Settings, Engine: button on the model card when no model is in use; opens the model list."
    )
    static let change = String(
      localized: "Change",
      comment: "Dictation Settings, Engine: button on the model card that opens the model list.")
    static let chooseAModel = String(
      localized: "Choose a model", comment: "Speech model list: the open list's title.")
    static let allRunOnYourMac = String(
      localized: "All models run on your Mac.",
      comment: "Speech model list: line under the open list's title.")
    static let downloadAgainLater = String(
      localized: "You can download it again later.",
      comment: "Speech model list, Remove a model: the line under the title.")
    static let close = String(
      localized: "Close", comment: "Speech model list: closes the open list.")
    static let back = String(
      localized: "Back", comment: "Speech model list, Remove a model: returns to the list.")
    static let cancel = String(
      localized: "Cancel", comment: "Speech model list: closes a box without changes.")
    static let startsWhenReady = String(
      localized: "Dictation starts when it is ready.",
      comment: "Dictation Settings, Engine: after a download line, when no model is in use.")
    static let noModelsOnMac = String(
      localized: "No models on this Mac",
      comment: "Speech model list: footer when no model is downloaded.")
    static let untilChooseOrDownload = String(
      localized: "Dictation won't work until you choose or download a model.",
      comment:
        "Speech model list: Remove confirm box, removing the model dictation uses while another model is on this Mac."
    )
    static let untilDownload = String(
      localized: "Dictation won't work until you download a model.",
      comment: "Speech model list: Remove confirm box, removing the last model on this Mac.")
    static let switchAnyway = String(
      localized: "Switch anyway",
      comment:
        "Dictation Settings, language warning box: switches although the model cannot transcribe the language."
    )
    static let downloadAnyway = String(
      localized: "Download & use anyway",
      comment:
        "Speech model list, language warning box: downloads and switches although the model cannot transcribe the language."
    )

    static func isDownloading(_ name: String, _ percent: Int) -> String {
      String(
        localized: "\(name) is downloading, \(percent)%.",
        comment:
          "Dictation Settings, Engine: line under the card while the picked model downloads. 1: model name, 2: percentage."
      )
    }

    static func isPausedAt(_ name: String, _ percent: Int) -> String {
      String(
        localized: "\(name) is paused at \(percent)%.",
        comment:
          "Dictation Settings, Engine: line under the card while the picked model's download is paused. 1: model name, 2: percentage."
      )
    }

    static func didNotDownload(_ name: String) -> String {
      String(
        localized: "\(name) did not download.",
        comment:
          "Dictation Settings, Engine: line under the card after the picked model's download failed. %@ is a model name."
      )
    }

    static func isDownloadingShort(_ name: String) -> String {
      String(
        localized: "\(name) is downloading.",
        comment:
          "Dictation Settings, Engine: open model list, line under the title while the picked model downloads. %@ is a model name."
      )
    }

    static func isPausedShort(_ name: String) -> String {
      String(
        localized: "\(name) is paused.",
        comment:
          "Dictation Settings, Engine: open model list, line under the title while the picked model's download is paused."
      )
    }

    static func staysInUseUntilReady(_ use: String) -> String {
      String(
        localized: "\(use) stays in use until it is ready.",
        comment: "Dictation Settings, Engine: after a download line. %@ is the model in use now.")
    }

    static func doesNotKnowStaysInUse(_ language: String, _ use: String) -> String {
      String(
        localized: "It does not know \(language), so \(use) stays in use.",
        comment:
          "Dictation Settings, Engine: after a download line, the new model cannot transcribe the language. 1: language name, 2: model in use."
      )
    }

    static func doesNotKnowStaysOff(_ language: String) -> String {
      String(
        localized: "It does not know \(language), so dictation stays off.",
        comment: "Dictation Settings, Engine: as above, no model in use. %@ is a language name.")
    }

    static func readyButDoesNotKnow(_ name: String, _ language: String) -> String {
      String(
        localized: "\(name) is ready, but it does not know \(language).",
        comment:
          "Dictation Settings, Engine: note when a finished download cannot transcribe the language set since. 1: model name, 2: language name."
      )
    }

    static func staysInUse(_ use: String) -> String {
      String(
        localized: "\(use) stays in use.",
        comment:
          "Dictation Settings, Engine: follows the note above or a failed download line. %@ is the model in use."
      )
    }

    static func needsMoreSpace(_ name: String, _ size: String) -> String {
      String(
        localized: "\(name) needs \(size) more space.",
        comment:
          "Dictation Settings, Engine: Remove a model, line under the title after a full-disk stop. 1: model name, 2: size."
      )
    }

    static func usedOnThisMac(_ size: String) -> String {
      String(
        localized: "\(size) used on this Mac",
        comment:
          "Speech model list: footer, the space all downloaded models take. %@ is a size, such as 2.3 GB."
      )
    }

    static func frees(_ size: String) -> String {
      String(
        localized: "This frees \(size).",
        comment: "Speech model list: Remove confirm box. %@ is a size, such as 886 MB.")
    }

    static func doesNotKnowTitle(_ name: String, _ language: String) -> String {
      String(
        localized: "\(name) does not know \(language)",
        comment:
          "Speech model list: title of the box before switching to a model that cannot transcribe the chosen language. The first %@ is a model name, the second a language name."
      )
    }

    static func ifYouSwitch(_ language: String) -> String {
      String(
        localized:
          "If you switch, Spoken language changes to Automatic and you can't dictate in \(language).",
        comment:
          "Dictation Settings, language warning box: the model is on this Mac. Spoken language and Automatic are in-app labels. %@ is a language name."
      )
    }

    static func whenReadyReplaces(_ name: String, _ use: String, _ language: String) -> String {
      String(
        localized:
          "When the download is ready, \(name) replaces \(use) and Spoken language changes to Automatic. Then you can't dictate in \(language).",
        comment:
          "Dictation Settings, language warning box before a download. 1: new model, 2: model in use, 3: language name."
      )
    }

    static func whenReadyStarts(_ name: String, _ language: String) -> String {
      String(
        localized:
          "When the download is ready, dictation starts with \(name) and Spoken language changes to Automatic. Then you can't dictate in \(language).",
        comment:
          "Dictation Settings, language warning box before a download, no model in use. 1: new model, 2: language name."
      )
    }

    static func keep(_ use: String) -> String {
      String(
        localized: "Keep \(use)",
        comment:
          "Speech model list, language warning box: closes it and keeps the model in use. %@ is a model name."
      )
    }

    static func use(_ other: String) -> String {
      String(
        localized: "Use \(other)",
        comment: "Speech model list: switches to the named model. %@ is a model name.")
    }

    static let useAnyway = String(
      localized: "Use anyway",
      comment:
        "Transcribe a File and EnviousMeet, language warning box: uses the model already on this Mac although it cannot transcribe the language."
    )

    static func removeTitle(_ name: String) -> String {
      String(
        localized: "Remove \(name)?",
        comment: "Speech model list: Remove confirm box title. %@ is a model name.")
    }

    static let removeButton = LocalizedStringResource(
      "Remove", comment: "Speech engine settings, remove confirm box: deletes the speech model.")

    static let meetingsUntilDownload = String(
      localized: "Meetings won't get a transcript until you download a speech engine again.",
      comment:
        "Speech engine settings, remove confirm box: the removed engine is the meeting engine and no other speech engine is downloaded."
    )

    static func notAvailableWith(_ name: String) -> String {
      String(
        localized: "Not available with \(name).",
        comment:
          "Dictation Settings, Engine: short line under Faster Transcription when the model cannot transcribe while you speak. %@ is a model name."
      )
    }

    /// The Language row's title in the Settings Map (the row draws `DictationLanguageRow.title`,
    /// the same key).
    static let languageTitle = LocalizedStringResource(
      "Spoken language", comment: "Dictation Settings, Engine: the language row's name; the language you dictate in.")
  }
}

extension SpeechModelPage {
  /// What only the meetings' card says.
  enum MeetingCopy {
    static let changesApply = LocalizedStringResource(
      "Changes apply to new meetings",
      comment: "EnviousMeet page, Transcription, After the call: note beside the heading.")
    static let chooseForTranscripts = String(
      localized: "Choose a model to get transcripts.",
      comment:
        "EnviousMeet page, Transcription, After the call: model card when no model is usable.")
    static let noModelChooseOne = String(
      localized: "No model in use. Choose one.",
      comment:
        "EnviousMeet page, Transcription, After the call: open model list, line under the title when no model is usable."
    )
    static let dictationUsesIt = String(
      localized: "Dictation uses it. Dictation won't work until you choose another model.",
      comment:
        "Speech model list: Remove confirm box, after This frees %@. The model is dictation's.")
    static let meetingsUseAnother = String(
      localized: "EnviousMeet uses it. New meetings then use another model on this Mac.",
      comment:
        "Speech model list: Remove confirm box. The model is EnviousMeet's and another is on this Mac."
    )
    static let meetingsGetNothing = String(
      localized: "EnviousMeet uses it. New meetings then get no transcript.",
      comment:
        "Speech model list: Remove confirm box. The model is EnviousMeet's and no other is on this Mac."
    )
    static let dictation = String(
      localized: "Dictation",
      comment:
        "Speech model list, Remove a model: who uses a model (with EnviousMeet, joined by ListFormatter)."
    )
    static let enviousMeet = String(
      localized: "EnviousMeet", comment: "Speech model list, Remove a model: who uses a model.")

    static func staysInUseUntilThen(_ use: String) -> String {
      String(
        localized: "\(use) stays in use until then.",
        comment:
          "EnviousMeet page, Transcription, After the call: after a download line. %@ is the meeting model in use."
      )
    }

    static func twoModels(_ dictation: String) -> String {
      String(
        localized:
          "Dictation uses \(dictation). If you dictate during a meeting, both models load and your Mac can slow down.",
        comment:
          "EnviousMeet page, Transcription, After the call: note under the card when dictation uses another model. %@ is the dictation model."
      )
    }

    static func transcriptsWrong(_ language: String) -> String {
      String(
        localized:
          "If your meetings are in \(language), the transcripts will be wrong. Transcript language changes to Automatic.",
        comment:
          "EnviousMeet, language warning box. %@ is a language name; Transcript language and Automatic are in-app labels."
      )
    }
  }
}

// MARK: - Live facts

extension SpeechModelPage {
  /// Each model's install as the live owners report it: the library (Parakeet and Cohere), the
  /// Whisper setup service and Parakeet's delivery state, with the saved part of each model.
  @MainActor
  static func liveInstalls(
    library: SpeechModelLibrary?, whisper: WhisperSetupService?, delivery: ModelDeliveryHome?,
    freeBytes: Int64? = nil
  ) -> (
    installs: [SpeechModelID: Install], savedBytes: [SpeechModelID: Int64],
    unknown: Set<SpeechModelID>, leftovers: Set<SpeechModelID>, stillServes: Set<SpeechModelID>
  ) {
    var installs: [SpeechModelID: Install] = [:]
    var savedBytes: [SpeechModelID: Int64] = [:]
    var unknown: Set<SpeechModelID> = []
    for model in SpeechModelID.allCases {
      let installed = library?.installedSnapshot(model: model)
      if installed == nil { unknown.insert(model) }
      // An older Parakeet that failed to load is on disk beside the part of its replacement.
      let replacing = model == .parakeet && delivery?.parakeetV3Rejected == true
      let part = installed == true && !replacing ? nil : delivery?.savedPart(model)
      let saved = part?.percent
      savedBytes[model] = part?.bytes
      switch model {
      case .parakeet:
        installs[model] = install(
          parakeetInstalled: installed, olderRejected: delivery?.parakeetV3Rejected ?? false,
          needsRetry: delivery?.parakeetNeedsExplicitRetry ?? false,
          removing: library?.isRemovingParakeet ?? false,
          delivery: delivery?.parakeetState ?? .notReady, savedPercent: saved,
          freeBytes: freeBytes)
      case .whisper:
        installs[model] =
          whisper.map {
            install(
              whisper: $0.setupState, failure: delivery?.whisperFailure, removing: $0.isRemoving,
              savedPercent: saved, freeBytes: freeBytes)
          } ?? (installed == true ? .ready : .notDownloaded)
      case .cohereLarge, .cohereSmall:
        let facts = library?.cohere.facts[model]
        installs[model] = install(
          installed: installed, removing: facts?.isRemoving ?? false,
          delivery: facts?.delivery ?? .notReady, savedPercent: saved,
          freeBytes: freeBytes)
      }
    }
    // A blocked Ultra upgrade while v3 serves: the row offers Try Again, dictation still works.
    let stillServes: Set<SpeechModelID> =
      installs[.parakeet] == .failed(.couldNotLoad, saved: nil)
        && delivery?.parakeetRowIsBackgroundUpgrade == true ? [.parakeet] : []
    let leftovers = offeredLeftovers(library?.leftovers ?? [], whisperState: whisper?.setupState)
    return (installs, savedBytes, unknown, leftovers, stillServes)
  }

  /// #5414: Parakeet's background Ultra download as the list shows it: only while v3 serves under
  /// an upgrade target (`ModelDeliveryHome.parakeetRowIsBackgroundUpgrade`) and no explicit Try
  /// Again is owed. Downloading and paused are shown; idle, waiting for disk space and failed
  /// stay silent, as on 2.6.3's engine card (`SpeechEngineSettingsView.parakeetRow`).
  static func upgrade(
    rowIsBackgroundUpgrade: Bool, needsRetry: Bool,
    background: ParakeetUpgradeCoordinator.BackgroundUpgradeState
  ) -> SpeechModelChoice.Upgrade? {
    guard rowIsBackgroundUpgrade, !needsRetry else { return nil }
    switch background {
    case .downloading(let fraction, _, _): return .downloading(percent: percent(fraction))
    case .declined: return .paused
    case .idle, .deferredDisk, .failed: return nil
    }
  }

  @MainActor
  static func liveUpgrade(delivery: ModelDeliveryHome?) -> SpeechModelChoice.Upgrade? {
    guard let delivery else { return nil }
    return upgrade(
      rowIsBackgroundUpgrade: delivery.parakeetRowIsBackgroundUpgrade,
      needsRetry: delivery.parakeetNeedsExplicitRetry,
      background: delivery.parakeetBackgroundUpgrade)
  }

  /// The leftover files the list may offer to delete. Whisper's refresh reads `.checking` while
  /// it asks delivery again, also during a download, and the row shows that as not downloaded;
  /// files found then may be a transfer's own part, so the row offers no deletion (2.6.3 offered
  /// none while checking either; #5414 final review).
  static func offeredLeftovers(_ found: Set<SpeechModelID>, whisperState: WhisperSetupState?)
    -> Set<SpeechModelID>
  {
    whisperState == .checking ? found.subtracting([.whisper]) : found
  }

  /// Parakeet's Try Again after it stopped loading: grants a new round of tries and loads it now
  /// (`ModelDeliveryHome.retryParakeetUpgradeAndWarm`). No other model stops loading this way.
  /// Returns the warm-up it started, nil when nothing started.
  @MainActor @discardableResult
  static func retryLoad(_ model: SpeechModelID, delivery: ModelDeliveryHome?) -> Task<Void, Never>? {
    guard model == .parakeet else { return nil }
    return delivery?.retryParakeetUpgradeAndWarm()
  }

  /// What the language window reasons about, from the page's facts.
  static func languageModels(_ facts: Facts) -> DictationLanguageModels {
    DictationLanguageModels(
      inUse: facts.inUse ?? facts.selected,
      installed: Set(facts.rows.map(\.model).filter { facts.install($0) == .ready }),
      offered: facts.rows.map(\.model), name: { facts.name($0) })
  }

  /// Deletes `model` from this Mac; each owner refuses on its own and says why in a notice.
  @MainActor
  static func remove(
    _ model: SpeechModelID, library: SpeechModelLibrary?, whisper: WhisperSetupService?
  ) {
    switch model {
    case .parakeet: library?.removeParakeet()
    case .whisper: whisper?.removeModel()
    case .cohereLarge, .cohereSmall: library?.cohere.remove(model)
    }
  }

  /// Removal refusals and failures, in words, for every model.
  @MainActor
  static func removeNotices(library: SpeechModelLibrary?, whisper: WhisperSetupService?)
    -> [String]
  {
    var notices: [WhisperRemoveNotice] = []
    if let notice = library?.parakeetRemoveNotice { notices.append(notice) }
    if let notice = whisper?.removeNotice { notices.append(notice) }
    for model in [SpeechModelID.cohereLarge, .cohereSmall] {
      if let notice = library?.cohere.facts[model]?.removeNotice { notices.append(notice) }
    }
    return notices.map(SpeechEngineSettingsView.removeNoticeText)
  }

  /// Free space on the volume that holds the models, nil when unreadable.
  static func freeBytes() -> Int64? {
    let url = FileManager.default.homeDirectoryForCurrentUser
    let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
    return values?.volumeAvailableCapacityForImportantUsage
  }
}
