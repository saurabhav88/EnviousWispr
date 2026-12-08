import EnviousWisprCore
import EnviousWisprLivePreview
import EnviousWisprModelDelivery
import EnviousWisprServices
import Foundation
import Observation

/// #4105: the state and commands behind EnviousMeet > Models' Live words and transcript
/// language rows (plan §3.5, R1.2-R1.6, R2.4-R2.5, R3.1).
///
/// The bootstrapper owns one instance for the life of the app, so closing Settings mid-download
/// keeps the transfer's owner and reopening shows it still running instead of offering a second
/// one. Nothing here downloads on its own: opening, refreshing and choosing only read; a transfer
/// starts only from `download()`, after `MeetingDownloadAdmission` in the same step.
///
/// One choice owner: `appear()` asks the same `MeetingLiveWordsChoice.Initializer` meeting Start
/// asks, so the first ready guess is saved once, whichever comes first.
@MainActor
@Observable
final class MeetingLiveWordsRowModel {
  struct Environment {
    let choice: MeetingLiveWordsChoice.Initializer
    let settings: SettingsManager
    /// A meeting records or processes (`MeetingCoordinator.isMeetingActive`).
    let isMeetingActive: @MainActor () -> Bool
    /// The meeting-module catalogue: the only Apple installer, holding its locale claim until
    /// `downloadAndInstall` returns.
    let appleCatalog: ApplePackCatalog
    /// The Universal engine's delivery state (`ModelDeliveryHome.whisperPreviewState`); nil when
    /// this build has no Universal delivery.
    let universalState: @MainActor () -> DeliveryState?
    /// `ModelDeliveryHome.requestPreviewDownload` / `cancelPreviewDownload`: the existing
    /// transfer, its progress and Cancel, never a second copy. Start answers whether it was
    /// accepted: scheduled, already running, already here, or (#4325) queued until the meeting
    /// ends; false means no delivery in this build, or turned off remotely.
    let startUniversalDownload: @MainActor () -> Bool
    /// The delivery refused the last Download press, now or once its work ran
    /// (`ModelDeliveryHome.previewDownloadRefused`).
    let universalDownloadRefused: @MainActor () -> Bool
    let cancelUniversalDownload: @MainActor () -> Void
    /// #4325: a Universal request waits for the meeting to end (`previewDownloadQueued`).
    var universalDownloadQueued: @MainActor () -> Bool = { false }
    /// #4325: this page went back to Apple; the shared door stops the download only when
    /// dictation does not want Universal either (`previewChoiceChanged`).
    var previewChoiceChanged: @MainActor () -> Void = {}
    /// #4325: the shared Universal Remove (`removePreviewModel`); false when refused.
    var removeUniversal: @MainActor () -> Bool = { false }
  }

  /// What the row says now.
  enum Status: Equatable {
    /// The inventory is being read (never "downloading").
    case loading
    /// No engine and language chosen; `suggestion` is the guess that needs a download.
    case notSetUp(suggestion: MeetingLiveWordsChoice.Suggestion?)
    case ready(engine: LivePreviewEngineChoice, language: String)
    case notDownloaded(engine: LivePreviewEngineChoice, language: String)
    /// `fraction` nil is indeterminate: Apple reports no progress before it finishes.
    case downloading(engine: LivePreviewEngineChoice, language: String, fraction: Double?)
    /// The last download of this choice did not finish; Download again retries.
    case failed(engine: LivePreviewEngineChoice, language: String)
    /// Apple's meeting speech is not available on this Mac (below macOS 26, or no module).
    case appleUnavailable
  }

  enum DownloadOutcome: Equatable {
    case started
    /// A meeting records or processes: nothing started (`MeetingDownloadAdmission.refusal`).
    case refusedDuringMeeting
    /// Another Apple language is still downloading; one at a time.
    case busy
    /// Nothing to download for the current choice.
    case notNeeded
    /// The Universal download could not be scheduled (no delivery in this build, or turned off
    /// remotely); the row says so instead of offering it again.
    case unavailable
  }

  struct LanguageOption: Equatable, Identifiable {
    /// An exact BCP-47 tag (Apple) or a base code (Universal). Never Auto.
    let code: String
    let name: String
    var id: String { code }
  }

  private let environment: Environment

  /// The last inventory read; nil until the first read finishes.
  private(set) var inventory: MeetingLiveWordsChoice.Inventory?
  /// The stored choice and its resolution, read together.
  private(set) var snapshot: MeetingLiveWordsChoice.Initializer.Snapshot?
  /// The Apple tag downloading now. Kept apart from the selection, so choosing another language
  /// during a transfer never relabels it.
  private(set) var appleDownloadingTag: String?
  /// The Apple tag whose last download did not finish.
  private(set) var appleFailedTag: String?
  /// #5123: a sentence about the last Apple download that is not a failure: refused at the kept
  /// limit, no free claim, already downloading elsewhere, or downloaded but not held. Shown beside
  /// the card's own state; readiness stays the inventory's.
  private(set) var appleNotice: (tag: String, text: String, isLimitRefusal: Bool)?

  /// The notice, only while the card's choice is still the language it is about: switching
  /// language or engine must not leave a sentence about another language beside the new one.
  var visibleAppleNotice: String? {
    guard let notice = appleNotice else { return nil }
    switch status {
    case .notDownloaded(.apple, let tag), .failed(.apple, let tag), .ready(.apple, let tag),
      .downloading(.apple, let tag, _):
      return tag == notice.tag ? notice.text : nil
    case .notSetUp(let suggestion?) where suggestion.engine == .apple:
      return suggestion.language == notice.tag ? notice.text : nil
    default:
      return nil
    }
  }
  /// The Apple install in flight, readable so a test can join it.
  private(set) var appleDownloadTask: Task<Void, Never>?

  /// #5282: Apple's kept languages (shared with dictation, `LocaleClaims`) and the live keep
  /// limit, from the meeting catalogue's last read; empty and nil until read or without Apple.
  private(set) var appleKept: [LivePreviewPack] = []
  private(set) var appleKeepLimit: Int?
  /// #5282: the Apple tags this Mac's meeting module lists as supported (for "Download for
  /// meetings" on a kept row).
  private(set) var appleMeetingSupported: Set<String> = []
  /// #5282: the kept language a Remove is running for.
  private(set) var appleRemovingTag: String?
  /// #5282: a sentence about the last Remove that did not simply finish.
  private(set) var appleRemoveNotice: String?
  /// The language `appleRemoveNotice` is about, so a confirmed removal clears only its own.
  @ObservationIgnored private var appleRemoveNoticeTag: String?
  /// #5282: the installed Apple tag that stands in while the chosen Universal language downloads,
  /// read with the resolver meeting Start uses; `standInFor` is the Universal code it is for.
  private(set) var appleStandIn: (standInFor: String, tag: String?)?
  /// #5282: the one-click offer under Transcript language when the two languages differ.
  private(set) var bridge: Bridge?
  /// The Remove in flight, readable so a test can join it.
  private(set) var appleRemoveTask: Task<Void, Never>?
  /// The purge watch after a Remove; replaced by the next Remove.
  /// One watch per removed language, so a second Remove never stops the first one's recheck.
  private(set) var removalWatches: [String: Task<Void, Never>] = [:]
  /// How a Remove rechecks that macOS dropped the language (the dictation sheet's pace).
  var removalRecheck: (interval: Duration, attempts: Int) = (.seconds(5), 12)

  /// #5282: what the bridge line under Transcript language offers.
  enum Bridge: Equatable {
    /// Live Preview's engine can listen for the transcript language: use `tag` for it too.
    case useSame(transcript: String, tag: String)
    /// Apple cannot listen for it; Universal can.
    case useUniversal(transcript: String, code: String)

    var transcript: String {
      switch self {
      case .useSame(let code, _), .useUniversal(let code, _): code
      }
    }
  }

  /// Every refresh publishes only if no newer one started.
  private var refreshGeneration = 0
  /// Every user selection bumps this, so an older engine switch still looking up its language
  /// never overwrites a newer choice.
  private var selectionGeneration = 0

  init(environment: Environment) {
    self.environment = environment
  }

  /// The real meeting-module catalogue. Below macOS 26 it lists nothing and installs nothing
  /// (the row then reads Apple as unavailable from the inventory).
  static func liveMeetingCatalog() -> ApplePackCatalog {
    if #available(macOS 26.0, *) {
      return ApplePackCatalog(
        dependencies: .live(.meeting), claims: .shared, log: ApplePackCatalog.appLog("meeting"),
        report: LivePreviewPackTelemetry.sink(surface: "meeting"))
    }
    return ApplePackCatalog(
      dependencies: .init(supportedTags: { [] }, installedTags: { [] }, install: { _ in }),
      claims: .shared)
  }

  // MARK: - Reading

  /// The row appears: save the first ready guess through the shared initializer (as Start
  /// would), then read. Never downloads.
  func appear() async {
    _ = await environment.choice.materializeIfUnset()
    await refresh()
  }

  /// Re-reads the inventory and the stored choice. Never downloads.
  func refresh() async {
    refreshGeneration += 1
    let mine = refreshGeneration
    let inventory = await environment.choice.inventory()
    let snapshot = await environment.choice.peek()
    // #5282: the kept list, the stand-in and the bridge, read in the same pass.
    var room: PackCatalogState?
    if inventory.appleAvailable { room = await environment.appleCatalog.state() }
    let standIn = await Self.standIn(
      snapshot: snapshot, inventory: inventory, appleEquivalent: environment.choice.appleEquivalent)
    let bridge = await Self.bridge(
      engine: snapshot.storedEngine, live: snapshot.storedLanguage,
      transcript: environment.settings.meetingLanguageMode, inventory: inventory,
      appleEquivalent: environment.choice.appleEquivalent)
    guard mine == refreshGeneration else { return }
    self.inventory = inventory
    self.snapshot = snapshot
    self.appleKept = room?.kept ?? []
    self.appleKeepLimit = room?.limit
    self.appleMeetingSupported = Set(room?.packs.map(\.tag) ?? [])
    self.appleStandIn = standIn
    self.bridge = bridge
    // A failure the system has since resolved (the language is installed) is history.
    if let failed = appleFailedTag, inventory.appleInstalledTags.contains(failed) {
      appleFailedTag = nil
    }
    // #5123: "remove a language" is history once the user made room (in Live Preview settings).
    // Only the limit refusal clears this way; a may-be-removed warning stays.
    if appleNotice?.isLimitRefusal == true {
      let room = await environment.appleCatalog.state()
      guard mine == refreshGeneration, appleNotice?.isLimitRefusal == true else { return }
      if room.kept.count < room.limit { appleNotice = nil }
    }
  }

  var status: Status {
    guard let inventory, let snapshot else { return .loading }
    if snapshot.storedEngine == .apple, !inventory.appleAvailable { return .appleUnavailable }
    // The choice the row is about: the stored one, or the suggestion while nothing is stored.
    // Transfers and readiness are read for it the same way in every case (Codex chunk 6 r1).
    let engine: LivePreviewEngineChoice
    let language: String
    let readNow: Status
    switch snapshot.resolution {
    case .ready(let e, let l):
      (engine, language, readNow) = (e, l, .ready(engine: e, language: l))
    case .notDownloaded(let e, let l):
      (engine, language, readNow) = (e, l, .notDownloaded(engine: e, language: l))
    case .notSetUp(let suggestion?):
      (engine, language, readNow) = (
        suggestion.engine, suggestion.language, .notSetUp(suggestion: suggestion)
      )
    case .notSetUp(nil):
      return .notSetUp(suggestion: nil)
    }
    let transfer: Transfer
    switch engine {
    case .apple:
      transfer =
        appleDownloadingTag == language
        ? .active(fraction: nil) : appleFailedTag == language ? .failed : .none
    case .universal:
      // Live from the existing delivery owner: its progress, its arrival before the next
      // inventory read, and a removal after the last one.
      switch environment.universalState() {
      case .preparing, .verifying: transfer = .active(fraction: nil)
      case .downloading(let fraction, _, _): transfer = .active(fraction: fraction)
      case .admitted: transfer = .arrived
      case .failed: transfer = .failed
      case .notReady, .cancelled: transfer = .gone
      case nil: transfer = .none
      }
    }
    return Self.status(read: readNow, engine: engine, language: language, transfer: transfer)
  }

  /// What a download says about the choice, beside what the last read found.
  enum Transfer: Equatable {
    case none
    /// Running now; `fraction` nil is indeterminate.
    case active(fraction: Double?)
    /// The last attempt did not finish.
    case failed
    /// The model arrived since the last read.
    case arrived
    /// The model is not there (never downloaded, cancelled or removed).
    case gone
  }

  /// The one precedence rule (Codex chunk 6 r2): a running transfer first; then what is true
  /// now (an arrival is ready, a removal is not); a past failure only for a choice still
  /// missing, never over one the system now reports installed.
  static func status(
    read: Status, engine: LivePreviewEngineChoice, language: String, transfer: Transfer
  ) -> Status {
    let isReady = if case .ready = read { true } else { false }
    switch transfer {
    case .active(let fraction):
      return .downloading(engine: engine, language: language, fraction: fraction)
    case .arrived:
      return .ready(engine: engine, language: language)
    case .gone:
      return isReady ? .notDownloaded(engine: engine, language: language) : read
    case .failed:
      return isReady ? read : .failed(engine: engine, language: language)
    case .none:
      return read
    }
  }

  /// Advances on every write to the stored engine or language, whoever writes it (a meeting
  /// Start saving the first guess while Settings stays open, too); the row re-reads on it.
  var choiceGeneration: UInt64 { environment.settings.meetingLiveWordsChoiceGeneration }

  /// The stored engine and language (what the pickers show as selected).
  var selectedEngine: LivePreviewEngineChoice? { snapshot?.storedEngine }
  var selectedLanguage: String? { snapshot?.storedLanguage }

  /// #5282: Live Preview listens for another language than the locked transcript's. The line
  /// says so even when no one-click switch exists (`bridge` nil).
  var liveDiffersFromTranscript: Bool {
    MeetingLiveWordsChoice.languagesDiffer(liveWords: selectedLanguage, transcript: transcriptLanguage)
  }

  /// Whether Apple can be chosen on this Mac; Universal always can.
  var isAppleAvailable: Bool { inventory?.appleAvailable ?? false }

  /// The chosen engine's languages, never Auto: Apple's exact runtime tags with their localized
  /// names, or Universal's base codes from `LanguageCatalog`.
  func languages(for engine: LivePreviewEngineChoice) -> [LanguageOption] {
    guard let inventory else { return [] }
    let options: [LanguageOption]
    switch engine {
    case .apple:
      guard inventory.appleAvailable else { return [] }
      options = inventory.appleSupportedTags.map {
        LanguageOption(code: $0, name: ApplePackCatalog.localizedName(for: $0))
      }
    case .universal:
      options = inventory.universalCodes.map {
        LanguageOption(code: $0, name: LanguageCatalog.entry(for: $0).displayName)
      }
    }
    return options.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
  }

  /// A language's name as the row shows it: Apple's localized name for its tag, Universal's
  /// catalogue name for its code.
  func languageName(engine: LivePreviewEngineChoice, code: String) -> String {
    switch engine {
    case .apple: ApplePackCatalog.localizedName(for: code)
    case .universal: LanguageCatalog.entry(for: code).displayName
    }
  }

  /// "Available after the meeting." while a meeting records or processes; nil otherwise.
  var downloadRefusal: String? {
    // #5282: one Apple download at a time; another language's running download blocks this one.
    if let running = appleDownloadingTag {
      switch status {
      case .notDownloaded(.apple, let tag), .failed(.apple, let tag):
        if tag != running { return String(localized: MeetingTranscriptionCopy.waitsForCurrentDownload) }
      case .notSetUp(let suggestion?) where suggestion.engine == .apple:
        if suggestion.language != running {
          return String(localized: MeetingTranscriptionCopy.waitsForCurrentDownload)
        }
      default: break
      }
    }
    // #5282: the kept list is full and this language is not kept: Download would be refused.
    // Where macOS keeps no languages at all, no Remove can help.
    let keptFull =
      appleKeepLimit == 0 ? LivePreviewSettingsCopy.keptZeroCapacity : LivePreviewSettingsCopy.meetingKeptFull
    switch status {
    case .notDownloaded(.apple, let tag), .failed(.apple, let tag):
      if appleKeptListBlocks(tag) { return keptFull }
    case .notSetUp(let suggestion?) where suggestion.engine == .apple:
      if appleKeptListBlocks(suggestion.language) { return keptFull }
    default: break
    }
    // #4325: only Apple's installer waits for the meeting; a Universal Download press queues.
    guard environment.isMeetingActive() else { return nil }
    switch status {
    case .notDownloaded(.universal, _), .failed(.universal, _): return nil
    case .notSetUp(let suggestion?) where suggestion.engine == .universal: return nil
    default: return MeetingDownloadAdmission.refusal
    }
  }

  // MARK: - Choosing

  /// Switches the engine, keeping the language when the new engine has it (the shared policy:
  /// an installed Apple region first, else Apple's equivalent; Universal's base code), else
  /// clearing it. With no language stored yet, the engine is preselected with the dictation
  /// language's match, so the row never shows an engine with an empty language while a guess
  /// would be used, and the pair is the user's choice from then on (Codex chunk 7 r1). A newer
  /// selection made during the lookup wins.
  func selectEngine(_ engine: LivePreviewEngineChoice) async {
    guard engine != .apple || isAppleAvailable else { return }
    selectionGeneration += 1
    let mine = selectionGeneration
    let settings = environment.settings
    let previous = savedChoice
    let current =
      settings.meetingLiveWordsLanguage ?? MeetingLiveWordsChoice.guessCode(settings.languageMode)
    let inventory = await environment.choice.inventory()
    let kept = await MeetingLiveWordsChoice.switchedLanguage(
      to: engine, from: current, inventory: inventory,
      appleEquivalent: environment.choice.appleEquivalent)
    guard mine == selectionGeneration else { return }
    if let kept {
      settings.commitMeetingLiveWordsChoice(engine: engine, language: kept)
    } else {
      settings.meetingLiveWordsLanguage = nil
      settings.meetingLiveWordsEngine = engine
    }
    // #4325: picking Universal asks for its download through the shared door (queued during a
    // meeting); picking Apple lets a download nobody wants any more stop. Only the winning
    // selection reaches here.
    switch engine {
    // A switch that cleared the language (Universal has no Cantonese) waits for a language
    // before downloading, so the row never hides a running transfer behind "choose a language".
    case .universal:
      if kept != nil { requestUniversalDownload(restoring: previous) }
    case .apple: environment.previewChoiceChanged()
    }
    await refresh()
  }

  /// #5282: the Apple window's "Choose a Universal language": Universal with no language, so the
  /// window lists Universal's languages and nothing is saved for, or downloaded before, a pick.
  /// Nothing is saved until a pick: closing the window keeps the working choice (#5282 review).
  func chooseUniversalLanguage() {
    browsingUniversal = true
  }

  /// The language window closed: a Universal list opened from the Apple window ends with it.
  func endBrowsing() {
    browsingUniversal = false
  }

  /// The Apple window is showing Universal's languages for a pick (`chooseUniversalLanguage`).
  private(set) var browsingUniversal = false

  /// The engine the language window lists for now.
  var windowEngine: LivePreviewEngineChoice? { browsingUniversal ? .universal : effectiveEngine }

  /// The engine the language window lists for: the saved one, else the suggestion's, else
  /// Apple where it runs and Universal elsewhere (#5282: macOS 14 and 15, or Apple not ready,
  /// save no engine until a choice). nil only while the first read has not finished.
  var effectiveEngine: LivePreviewEngineChoice? {
    if let selectedEngine { return selectedEngine }
    guard inventory != nil else { return nil }
    // The suggestion from the saved choice, not from `status`: a suggested Universal download
    // turns `status` into downloading, and the window must keep Universal's list meanwhile.
    if case .notSetUp(let suggestion?) = snapshot?.resolution { return suggestion.engine }
    return isAppleAvailable ? .apple : .universal
  }

  /// #5282: whether a language picked now completes a Universal choice and so asks for the
  /// Universal download (`selectLanguage`), with the model not on this Mac: the window says so.
  var languagePickStartsUniversalDownload: Bool {
    if browsingUniversal { return inventory?.universalInstalled == false }
    let saved = environment.settings.meetingLiveWordsEngine
    guard (saved ?? effectiveEngine) == .universal, inventory?.universalInstalled == false else {
      return false
    }
    return saved == nil || environment.settings.meetingLiveWordsLanguage == nil
  }

  /// Chooses a language for the current engine, exactly as picked (an Apple tag stays exact).
  /// With no engine saved, the window's engine is saved with it (#5282).
  /// `listedFor` is the engine the window listed `code` under: a row built before an engine
  /// switch landed writes nothing, so it can never undo that switch.
  func selectLanguage(_ code: String, listedFor: LivePreviewEngineChoice? = nil) async {
    if browsingUniversal, listedFor == .universal {
      // The Apple window's Universal list: Universal and the language are saved together, now.
      browsingUniversal = false
      // A meeting that started while the list was open: nothing changes until it ends.
      guard universalSwitchCanStart else { return }
      await useUniversal(for: code)
      return
    }
    let saved = environment.settings.meetingLiveWordsEngine
    guard let engine = saved ?? effectiveEngine, listedFor == nil || listedFor == engine else {
      return
    }
    let hadLanguage = environment.settings.meetingLiveWordsLanguage != nil
    selectionGeneration += 1
    environment.settings.commitMeetingLiveWordsChoice(engine: engine, language: code)
    // The pick that completes a Universal choice (no engine saved yet, or a switch that cleared
    // the language) asks for its download (queued during a meeting), as picking the engine
    // does; a later language change asks nothing more.
    if engine == .universal, saved == nil || !hadLanguage {
      _ = environment.startUniversalDownload()
    }
    await refresh()
  }

  /// #5282: an Apple language that needs a download, chosen in the language window: saves it and
  /// starts its download in one main-actor step, so a later choice can never be downloaded in its
  /// place. During a meeting, or when the kept list is full and the language is not kept, the
  /// choice is saved and nothing downloads (the row then says why).
  @discardableResult
  func selectAndDownloadApple(_ tag: String, restoreOnRefusal: Bool = false) -> DownloadOutcome {
    guard let inventory, inventory.appleAvailable, inventory.appleSupportedTags.contains(tag),
      // A row built before a switch to Universal landed never saves Apple again.
      (environment.settings.meetingLiveWordsEngine ?? .apple) == .apple
    else {
      return .notNeeded
    }
    let previous = environment.settings.meetingLiveWordsEngine.flatMap { engine in
      environment.settings.meetingLiveWordsLanguage.map { (engine: engine, language: $0) }
    }
    selectionGeneration += 1
    environment.settings.commitMeetingLiveWordsChoice(engine: .apple, language: tag)
    defer { Task { await self.refresh() } }
    guard !inventory.appleInstalledTags.contains(tag) else { return .notNeeded }
    guard MeetingDownloadAdmission.canStart(meetingActive: environment.isMeetingActive()) else {
      return .refusedDuringMeeting
    }
    guard !appleKeptListBlocks(tag) else { return .notNeeded }
    return startAppleDownload(
      tag, restoreOnRefusal: restoreOnRefusal ? previous : nil, selection: selectionGeneration)
  }

  /// #5282: the kept list is full and `tag` is not one of them, so its download would be refused
  /// (a tag already kept, by dictation too, may still download: `LocaleClaims` limits new keeps).
  func appleKeptListBlocks(_ tag: String) -> Bool {
    guard let limit = appleKeepLimit else { return false }
    return appleKept.count >= limit && !appleKept.contains { $0.tag == tag }
  }

  /// #5282: Universal for a language Apple cannot listen for, from the language window's footer
  /// or the bridge line: saves both and asks for Universal's download (queued during a meeting).
  /// If the delivery refuses the download at once (no delivery, kill switch), the working choice
  /// comes back and the row says why, so the next meeting keeps its Live Preview (#5282 review).
  func useUniversal(for code: String) async {
    let previous = savedChoice
    selectionGeneration += 1
    environment.settings.commitMeetingLiveWordsChoice(
      engine: .universal, language: MeetingLiveWordsChoice.catalogueCode(code))
    requestUniversalDownload(restoring: previous)
    await refresh()
  }

  /// The saved engine and language, when both are saved.
  private var savedChoice: (engine: LivePreviewEngineChoice, language: String)? {
    let settings = environment.settings
    return settings.meetingLiveWordsEngine.flatMap { engine in
      settings.meetingLiveWordsLanguage.map { (engine: engine, language: $0) }
    }
  }

  /// #5282: every switch to Universal asks for its download here. If the delivery refuses at
  /// once (no delivery, kill switch) while the model is not on this Mac, the working Apple
  /// choice the switch replaced comes back and the row says why, so the next meeting keeps its
  /// Live Preview.
  private func requestUniversalDownload(
    restoring previous: (engine: LivePreviewEngineChoice, language: String)?
  ) {
    let needed = universalNeedsDownload
    guard !environment.startUniversalDownload(), let previous, previous.engine == .apple, needed
    else { return }
    selectionGeneration += 1
    environment.settings.commitMeetingLiveWordsChoice(
      engine: previous.engine, language: previous.language)
    appleNotice = (
      tag: previous.language,
      text: String(localized: MeetingTranscriptionCopy.universalSwitchRefused),
      isLimitRefusal: false
    )
  }

  /// #5282: the bridge line's button. Commits only the offer the line showed, and only if no
  /// other choice or transcript change landed since it was read.
  func applyBridge(_ shown: Bridge) async {
    guard bridge == shown, case .locked(let code) = transcriptLanguage, code == shown.transcript
    else { return }
    // The offer must still follow from the SAVED choice: an engine switch whose refresh has not
    // landed yet leaves `bridge` and `selectedEngine` describing the old engine.
    let settings = environment.settings
    let engine = settings.meetingLiveWordsEngine
    let live = settings.meetingLiveWordsLanguage
    let transcript = settings.meetingLanguageMode
    let selection = selectionGeneration
    let stored = choiceGeneration
    guard let inventory,
      await Self.bridge(
        engine: engine, live: live, transcript: transcript, inventory: inventory,
        appleEquivalent: environment.choice.appleEquivalent) == shown,
      // Nothing moved while the offer was re-read.
      settings.meetingLiveWordsEngine == engine, settings.meetingLiveWordsLanguage == live,
      settings.meetingLanguageMode == transcript,
      // No choice started (an engine switch still looking up its language) or saved meanwhile.
      selection == selectionGeneration, stored == choiceGeneration
    else { return }
    switch shown {
    case .useSame(_, let tag) where engine == .apple && !appleInstalled(tag):
      // The language needs a download: save it and start it in one step, as the window's rows
      // do, so the button's "and download" holds (#5282 review).
      guard bridgeCanStart(shown) else { return }
      selectAndDownloadApple(tag, restoreOnRefusal: true)
    case .useSame(_, let tag):
      guard let engine else { return }
      selectionGeneration += 1
      environment.settings.commitMeetingLiveWordsChoice(engine: engine, language: tag)
      await refresh()
    case .useUniversal(_, let universalCode):
      guard bridgeCanStart(shown) else { return }
      await useUniversal(for: universalCode)
    }
  }

  /// #5282: the Universal model is not on this Mac, so choosing Universal also downloads it.
  /// Read from the live delivery state first: a removal elsewhere lands there before the next
  /// inventory read (#5282 review).
  var universalNeedsDownload: Bool {
    if let state = environment.universalState() { return state != .admitted }
    return inventory?.universalInstalled == false
  }

  /// #5282: the bridge's press also starts (or queues) a download.
  func bridgeDownloads(_ bridge: Bridge) -> Bool {
    switch bridge {
    case .useSame(_, let tag): selectedEngine == .apple && !appleInstalled(tag)
    case .useUniversal: universalNeedsDownload
    }
  }

  /// #5282: an Apple language that needs a download replaces a working choice only when its
  /// download can start now; otherwise the button waits (the next meeting keeps the old one).
  func bridgeCanStart(_ bridge: Bridge) -> Bool {
    guard bridgeDownloads(bridge) else { return true }
    switch bridge {
    case .useSame(_, let tag):
      return !meetingActive && appleDownloadingTag == nil && appleKeepLimit != 0
        && !appleKeptListBlocks(tag)
    case .useUniversal:
      return universalSwitchCanStart
    }
  }

  /// #5282 review: a switch to Universal for a language Apple cannot listen for replaces the
  /// working Apple choice, and Apple cannot stand in for the new language. During a meeting its
  /// download would only be queued, and a refusal when the meeting ends would leave the next
  /// meeting with no Live Preview, so the switch waits until the meeting ends.
  var universalSwitchCanStart: Bool { !(meetingActive && universalNeedsDownload) }

  /// The bridge for these values: shown only when the transcript is locked to a language and
  /// Live Preview is set to another (compared as catalogue codes, Cantonese apart).
  static func bridge(
    engine: LivePreviewEngineChoice?, live: String?, transcript: LanguageMode,
    inventory: MeetingLiveWordsChoice.Inventory,
    appleEquivalent: @Sendable (String) async -> String?
  ) async -> Bridge? {
    guard let engine, let live, case .locked(let code) = transcript,
      MeetingLiveWordsChoice.languagesDiffer(liveWords: live, transcript: transcript)
    else { return nil }
    if let tag = await MeetingLiveWordsChoice.language(
      for: engine, from: code, inventory: inventory, appleEquivalent: appleEquivalent)
    {
      return .useSame(transcript: code, tag: tag)
    }
    let universal = MeetingLiveWordsChoice.catalogueCode(code)
    if engine == .apple, inventory.universalCodes.contains(universal) {
      return .useUniversal(transcript: code, code: universal)
    }
    return nil
  }

  // MARK: - Kept Apple languages

  /// #5282: the kept language whose Remove is waiting for the user's yes.
  private(set) var appleRemoveConfirming: String?

  /// Remove asks first: dictation shares the kept list.
  func askToRemoveApplePack(_ tag: String) {
    appleRemoveNotice = nil
    appleRemoveConfirming = tag
  }

  /// The language window closed: a Remove still asking is dropped, and a sentence about the last
  /// Remove ends with the visit (macOS may let go of a Dictation-only language later, which this
  /// window cannot watch, #5282 review).
  func cancelRemoveApplePack() {
    appleRemoveConfirming = nil
    appleRemoveNotice = nil
    appleRemoveNoticeTag = nil
  }

  /// Whether Apple's meeting module has `tag` on this Mac (last read).
  func appleInstalled(_ tag: String) -> Bool {
    inventory?.appleInstalledTags.contains(tag) ?? false
  }

  /// A meeting records or processes now.
  var meetingActive: Bool { environment.isMeetingActive() }

  /// #5282: stop keeping an Apple language, from the meeting language window. The keep list is
  /// shared with dictation. Refused while a meeting is active.
  func removeApplePack(_ tag: String) {
    guard appleRemovingTag == nil else { return }
    guard MeetingDownloadAdmission.canStart(meetingActive: environment.isMeetingActive()) else {
      appleRemoveNotice = MeetingDownloadAdmission.refusal
      return
    }
    appleRemoveConfirming = nil
    appleRemovingTag = tag
    appleRemoveNotice = nil
    removalWatches[tag]?.cancel()
    appleRemoveTask = Task { [weak self, catalog = environment.appleCatalog] in
      let (result, fresh) = await catalog.remove(tag: tag)
      guard let self else { return }
      self.appleKept = fresh.kept
      self.appleKeepLimit = fresh.limit
      self.appleMeetingSupported = Set(fresh.packs.map(\.tag))
      self.appleRemovingTag = nil
      // A refused release whose removal was saved (gone from the kept list) is pending: macOS
      // lets go later, and nothing is left to press again.
      let pending = result == .releaseRefused && !fresh.kept.contains(where: { $0.tag == tag })
      self.appleRemoveNotice =
        pending
        ? String(localized: MeetingTranscriptionCopy.removePending) : Self.removeNotice(result)
      self.appleRemoveNoticeTag = pending ? tag : nil
      await self.refresh()
      // A pending removal is watched too (#5282 review): a later sweep can release and purge the
      // language while this window stays open, and the row must not keep saying Ready.
      if result == .released || result == .deferred || pending,
        fresh.packs.contains(where: { $0.tag == tag && $0.isInstalled })
      {
        self.watchRemoval(of: tag, afterRelease: result == .deferred || pending)
      }
    }
  }

  static func removeNotice(_ result: RemoveResult) -> String? {
    switch result {
    case .released, .deferred: nil
    case .refusedInProgress: LivePreviewSettingsCopy.packDownloadInProgress
    case .releaseRefused: String(localized: MeetingTranscriptionCopy.removeRefused)
    case .notKept: String(localized: MeetingTranscriptionCopy.removeNotKept)
    }
  }

  /// macOS lists a removed language for a while: recheck at the dictation sheet's pace, after a
  /// deferred release settles, and publish once it is gone.
  private func watchRemoval(of tag: String, afterRelease: Bool) {
    let (interval, attempts) = removalRecheck
    removalWatches[tag] = Task { [weak self, catalog = environment.appleCatalog] in
      if afterRelease { await catalog.waitUntilRemovalSettles(tag: tag) }
      for _ in 0..<attempts {
        try? await Task.sleep(for: interval)
        guard !Task.isCancelled, self != nil else { return }
        let stillThere = await catalog.state().packs.contains { $0.tag == tag && $0.isInstalled }
        if !stillThere {
          // macOS let go: a "kept for now" sentence about this language is no longer true.
          if let self, self.appleRemoveNoticeTag == tag {
            self.appleRemoveNotice = nil
            self.appleRemoveNoticeTag = nil
          }
          await self?.refresh()
          return
        }
      }
    }
  }

  // MARK: - Downloading

  /// Downloads the current choice's model. Refused while a meeting is active: the admission and
  /// the start are one main-actor step, with no suspension between them.
  @discardableResult
  func download() -> DownloadOutcome {
    // #4325: a Universal download asked for during a meeting waits for it to end (the shared
    // door queues it); Apple's installer keeps the meeting refusal.
    switch status {
    case .notDownloaded(.universal, _), .failed(.universal, _):
      return startUniversalDownload()
    case .notSetUp(let suggestion?) where suggestion.engine == .universal:
      return startUniversalDownload()
    default:
      break
    }
    guard MeetingDownloadAdmission.canStart(meetingActive: environment.isMeetingActive()) else {
      return .refusedDuringMeeting
    }
    switch status {
    case .notDownloaded(.apple, let tag), .failed(.apple, let tag):
      return startAppleDownload(tag)
    case .notDownloaded(.universal, _), .failed(.universal, _):
      return startUniversalDownload()
    case .notSetUp(let suggestion?):
      // Not set up yet: download the guess's model; the choice is saved once it is ready (the
      // Apple task saves it; for Universal, the next appearance or Start does).
      switch suggestion.engine {
      case .apple: return startAppleDownload(suggestion.language)
      case .universal: return startUniversalDownload()
      }
    case .loading, .notSetUp(nil), .ready, .downloading, .appleUnavailable:
      return .notNeeded
    }
  }

  /// Cancels the Universal download (Apple's installer offers no Cancel).
  func cancelDownload() {
    if case .downloading(.universal, _, _) = status {
      environment.cancelUniversalDownload()
    } else if universalDownloadQueued {
      environment.cancelUniversalDownload()
    }
  }

  /// #4325: a Universal request waits for the meeting to end.
  var universalDownloadQueued: Bool { environment.universalDownloadQueued() }

  /// #4325: the Universal model is on this Mac, so its card offers Remove.
  var universalInstalled: Bool { environment.universalState() == .admitted }

  /// #4325: Apple's meeting module has an installed language for `code`, so it fills in while
  /// Universal downloads (the meeting resolves the exact tag at Start).
  func appleCanStandIn(forUniversal code: String) -> Bool {
    // #5282: the resolver meeting Start uses, so Cantonese is never covered by Mandarin.
    guard let appleStandIn, appleStandIn.standInFor == code else { return false }
    return appleStandIn.tag != nil
  }

  private static func standIn(
    snapshot: MeetingLiveWordsChoice.Initializer.Snapshot, inventory: MeetingLiveWordsChoice.Inventory,
    appleEquivalent: @Sendable (String) async -> String?
  ) async -> (standInFor: String, tag: String?)? {
    guard snapshot.storedEngine == .universal, let code = snapshot.storedLanguage else { return nil }
    let tag = await MeetingLiveWordsChoice.installedAppleStandIn(
      forUniversal: code, inventory: inventory, appleEquivalent: appleEquivalent)
    return (MeetingLiveWordsChoice.catalogueCode(code), tag)
  }

  /// #4325: "Available after the meeting." while a meeting is active, in place of an enabled
  /// Universal Remove; nil otherwise.
  var downloadRefusalForRemove: String? {
    environment.isMeetingActive() ? MeetingDownloadAdmission.refusal : nil
  }

  /// #4325: the shared Universal Remove; refused while a meeting is active.
  @discardableResult
  func removeUniversal() -> Bool { environment.removeUniversal() }

  private func startUniversalDownload() -> DownloadOutcome {
    environment.startUniversalDownload() ? .started : .unavailable
  }

  /// The delivery refused the last Universal Download press, at once or once its work ran; the
  /// row says so beside its Download, which stays there for a retry.
  var universalDownloadUnavailable: Bool { environment.universalDownloadRefused() }

  /// `restoreOnRefusal`: the working choice a bridge press replaced. If macOS refuses this
  /// download (another download holds the app-wide slot, maybe from Dictation) and nothing was
  /// chosen since, it comes back and the refusal shows beside it (#5282 review).
  private func startAppleDownload(
    _ tag: String,
    restoreOnRefusal: (engine: LivePreviewEngineChoice, language: String)? = nil,
    selection: Int? = nil
  ) -> DownloadOutcome {
    guard appleDownloadingTag == nil else { return .busy }
    // Set before the first suspension: the row shows the spinner on the press, and a second
    // press cannot slip in behind it.
    appleDownloadingTag = tag
    appleFailedTag = nil
    appleNotice = nil
    // Owned here, not by a view: closing Settings never cancels it, and the catalogue holds the
    // locale claim until `downloadAndInstall` returns. `[weak self]` so the task never keeps the
    // model alive (the bootstrapper does).
    appleDownloadTask = Task { [weak self, catalog = environment.appleCatalog] in
      let landed: Bool
      var notice: String?
      var isLimitRefusal = false
      do {
        let result = try await catalog.install(tag: tag)
        landed = result.packs.contains { $0.tag == tag && $0.isInstalled }
        if result.outcome == .installedUnsecured {
          notice = LivePreviewSettingsCopy.unsecuredNotice(ApplePackCatalog.localizedName(for: tag))
        }
      } catch {
        // Apple can install and then throw: the system's list is the authority.
        let fresh = await catalog.state()
        landed = fresh.packs.contains { $0.tag == tag && $0.isInstalled }
        switch LivePreviewPacksModel.notice(for: error, limit: fresh.limit, tag: tag) {
        case .limitReached?:
          notice = LivePreviewSettingsCopy.meetingKeptFull
          isLimitRefusal = true
        case .zeroCapacity?: notice = LivePreviewSettingsCopy.keptZeroCapacity
        case .noFreeSlot?: notice = LivePreviewSettingsCopy.packNoFreeSlot
        // #5282: one Apple download runs at a time across the app; the running one may be this
        // language or another, started in Dictation, so the sentence names neither.
        case .downloadInProgress?:
          notice = String(localized: MeetingTranscriptionCopy.downloadSlotBusy)
        case .unsecured?, nil:
          // Installed and THEN threw, without our keep: macOS may delete it, so say so.
          let keptIt = fresh.kept.contains { $0.tag == tag }
          notice =
            landed && !keptIt
            ? LivePreviewSettingsCopy.unsecuredNotice(ApplePackCatalog.localizedName(for: tag)) : nil
        }
      }
      guard let self else { return }
      var noticeTag = tag
      if !landed, notice != nil, let restore = restoreOnRefusal, selection == self.selectionGeneration,
        self.environment.settings.meetingLiveWordsEngine == .apple,
        self.environment.settings.meetingLiveWordsLanguage == tag
      {
        self.selectionGeneration += 1
        self.environment.settings.commitMeetingLiveWordsChoice(
          engine: restore.engine, language: restore.language)
        noticeTag = restore.language
      }
      await self.refresh()
      // Released only after the refresh settled, so a retry never races this task's results.
      self.appleDownloadingTag = nil
      self.appleNotice = notice.map { (tag: noticeTag, text: $0, isLimitRefusal: isLimitRefusal) }
      // A refusal is not a failed download: no "Try again" beside a sentence that says why.
      self.appleFailedTag = (landed || notice != nil) ? nil : tag
      if landed { _ = await self.environment.choice.materializeIfUnset() }
      await self.refresh()
    }
    return .started
  }

  // MARK: - Transcript language

  /// The final transcript's language (`meetingLanguageMode`), Auto included. A change applies to
  /// the next meeting: a recorded meeting keeps the language it started with.
  var transcriptLanguage: LanguageMode {
    get { environment.settings.meetingLanguageMode }
    set {
      environment.settings.meetingLanguageMode = newValue
      // #5282: the bridge line follows the transcript language.
      Task { await refresh() }
    }
  }

}
