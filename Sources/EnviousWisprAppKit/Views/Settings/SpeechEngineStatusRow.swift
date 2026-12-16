import EnviousWisprASR
import EnviousWisprCore
import EnviousWisprServices
import SwiftUI

/// #4578: one speech engine's install state and the operation running on it, as both Settings
/// tabs show it (Dictation > Engine and EnviousMeet > Models). Pure: built from the installation
/// owner's facts (`SpeechModelLibrary`, Whisper's setup service) and the existing Parakeet
/// delivery row; never a second readiness read.
struct SpeechEngineStatus: Equatable {
  enum Install: Equatable {
    case checking
    case ready
    case notInstalled(leftovers: Bool)
    case removing
  }

  /// Who a button acts on. Parakeet keeps its three owners (#3546): the serving model's own
  /// download, the background Ultra upgrade, and the explicit Retry after loading failed.
  enum Owner: Equatable {
    case parakeetForeground, parakeetUpgrade, parakeetRetry
    case whisper
    /// Whisper's "Something went wrong": Try Again re-detects.
    case whisperDetect
  }

  enum Operation: Equatable {
    /// A download, check or verification in progress; `fraction` draws a bar.
    case working(title: String, detail: String?, fraction: Double?, cancel: Owner?)
    case paused(title: String, resume: Owner, cancel: Owner?)
    case failed(title: String, detail: String?, retry: Owner)
  }

  var install: Install
  var operation: Operation?

  /// Remove is offered on every downloaded engine, picked or not.
  var offersRemove: Bool { install == .ready }
  /// Set up model is offered when nothing is downloaded and nothing is under way.
  var offersSetUp: Bool {
    if case .notInstalled = install, operation == nil { return true }
    return false
  }
  var offersLeftoverRemoval: Bool { showsInstallLine && install == .notInstalled(leftovers: true) }
  /// An operation's own status replaces the missing-model status while work is underway.
  /// A ready model can still be used during a background upgrade.
  var showsInstallLine: Bool {
    if case .working = operation { return install == .ready }
    return true
  }
  var isPaused: Bool {
    if case .paused = operation { return true }
    return false
  }

  static func parakeet(
    installed: Bool?, removing: Bool, leftovers: Bool, installWanted: Bool = true,
    row: SpeechEngineSettingsView.ParakeetRow?
  ) -> SpeechEngineStatus {
    if removing { return SpeechEngineStatus(install: .removing, operation: nil) }
    let install: Install =
      switch installed {
      case true?: .ready
      case false?: .notInstalled(leftovers: leftovers)
      case nil: .checking
      }
    guard let row else { return SpeechEngineStatus(install: install, operation: nil) }
    // A recorded removal refuses Resume and Retry (only Set up model brings Parakeet back), so a
    // failed or interrupted removal offers Set up model and the leftover removal instead.
    if !installWanted, installed != true {
      return SpeechEngineStatus(install: install, operation: nil)
    }
    let owner: Owner =
      switch row.owner {
      case .foreground: .parakeetForeground
      case .backgroundUpgrade: .parakeetUpgrade
      case .retry: .parakeetRetry
      }
    // "Couldn't load" belongs to bytes that are there; with nothing downloaded the action is
    // Set up model, which also grants a fresh cycle.
    if owner == .parakeetRetry, installed == false {
      return SpeechEngineStatus(install: install, operation: nil)
    }
    let operation: Operation =
      if row.showsCancel {
        .working(title: row.title, detail: row.detail, fraction: row.fraction, cancel: owner)
      } else if row.action == .fastModelResume {
        .paused(title: row.title, resume: owner, cancel: owner)
      } else if row.action == .fastModelTryAgain {
        .failed(title: row.title, detail: row.detail, retry: owner)
      } else {
        .working(title: row.title, detail: row.detail, fraction: nil, cancel: nil)
      }
    return SpeechEngineStatus(install: install, operation: operation)
  }

  static func whisper(_ state: WhisperSetupState, removing: Bool, leftovers: Bool = false)
    -> SpeechEngineStatus
  {
    // A removal drains through intermediate delivery states; none of them offers an action.
    if removing { return SpeechEngineStatus(install: .removing, operation: nil) }
    switch state {
    case .checking:
      return SpeechEngineStatus(install: .checking, operation: nil)
    case .notDownloaded:
      return SpeechEngineStatus(install: .notInstalled(leftovers: leftovers), operation: nil)
    case .downloading(let progress, let status):
      return SpeechEngineStatus(
        install: .notInstalled(leftovers: leftovers),
        operation: .working(
          title: SpeechEngineStatusCopy.downloading, detail: status, fraction: progress,
          cancel: .whisper))
    case .paused:
      return SpeechEngineStatus(
        install: .notInstalled(leftovers: leftovers),
        operation: .paused(title: SpeechEngineStatusCopy.paused, resume: .whisper, cancel: .whisper))
    case .ready:
      return SpeechEngineStatus(install: .ready, operation: nil)
    case .error(let message):
      return SpeechEngineStatus(
        install: .notInstalled(leftovers: leftovers),
        operation: .failed(
          title: SpeechEngineStatusCopy.somethingWentWrong, detail: message,
          retry: .whisperDetect))
    }
  }

  /// The confirm box before Remove, or nil when the engine is neither the dictation nor the
  /// meeting engine (it is removed at once). An engine in use always asks; its sentences depend
  /// on what stays downloaded: meetings use another downloaded engine on their own, so they get
  /// a sentence only when none is left, and the box may then carry only its title.
  static func removalConfirmation(
    engine: ASRBackendType, dictationEngine: ASRBackendType, meetingEngine: ASRBackendType,
    otherInstalled other: ASRBackendType?
  ) -> (title: String, message: String)? {
    let forDictation = dictationEngine == engine
    let forMeetings = meetingEngine == engine
    guard forDictation || forMeetings else { return nil }
    var lines: [String] = []
    if forDictation {
      lines.append(
        other.map {
          SpeechEngineStatusCopy.dictationUntilChoose(
            other: $0.displayName, engine: engine.displayName)
        } ?? SpeechEngineStatusCopy.dictationUntilDownload)
    }
    if forMeetings, other == nil { lines.append(SpeechEngineStatusCopy.meetingsUntilDownload) }
    return (SpeechEngineStatusCopy.removeTitle(engine.displayName), lines.joined(separator: " "))
  }
}

/// #4578: the status line on each engine card and under the selected engine's summary, the
/// same on both Settings tabs. Remove asks first only when the engine is in use.
struct SpeechEngineStatusRow: View {
  /// Where the row sits. Only the Dictation summary registers Settings Map places (one place
  /// per id) and reports the preparing impression; the cards and EnviousMeet's tab do not.
  enum Place { case dictationSummary, dictationCard, meetings }

  let engine: ASRBackendType
  let place: Place
  /// #5282: EnviousMeet's model window picks the card when its Set up model or Resume is
  /// pressed (never on a check retry, Cancel or Remove). It returns how to put the previous
  /// choice back, which the row calls when the download is refused. nil elsewhere.
  var onSelectEngine: (() -> (@MainActor () -> Void))? = nil

  @Environment(SettingsManager.self) private var settings
  @Environment(SetupCoordinator.self) private var setup
  @Environment(SpeechModelLibrary.self) private var library: SpeechModelLibrary?
  @Environment(ModelDeliveryHome.self) private var modelDelivery: ModelDeliveryHome?
  @Environment(EngineCoordinator.self) private var engineCoordinator: EngineCoordinator?
  @State private var pendingConfirmation: (title: String, message: String)?

  private var registers: Bool { place == .dictationSummary }

  private var status: SpeechEngineStatus {
    switch engine {
    case .parakeet:
      SpeechEngineStatus.parakeet(
        installed: library?.installedSnapshot(.parakeet),
        removing: library?.isRemovingParakeet ?? false,
        leftovers: library?.parakeetHasLeftovers ?? false,
        installWanted: library?.parakeetInstallWanted ?? true,
        row: modelDelivery.flatMap { SpeechEngineSettingsView.parakeetRow(of: $0) })
    case .whisper:
      SpeechEngineStatus.whisper(
        setup.whisperSetup.setupState, removing: setup.whisperSetup.isRemoving,
        leftovers: library?.whisperHasLeftovers ?? false)
    case .cohere:
      SpeechEngineStatus(install: .notInstalled(leftovers: false), operation: nil)
    }
  }

  private var meetingActive: Bool { setup.whisperSetup.isMeetingActive?() == true }

  private var removeNotice: WhisperRemoveNotice? {
    switch engine {
    case .parakeet: library?.parakeetRemoveNotice
    case .whisper: setup.whisperSetup.removeNotice
    case .cohere: nil
    }
  }

  var body: some View {
    let status = status
    // Keep the existing re-check destinations even when an operation replaces the install line.
    let showsRecheck = registers && status.install != .removing
      && (recheckAlwaysShown || status.operation == nil || status.isPaused)
    VStack(alignment: .leading, spacing: 6) {
      if status.showsInstallLine || showsRecheck {
        HStack(spacing: 8) {
          if status.showsInstallLine { installLine(status.install) }
          Spacer(minLength: 8)
          if status.offersRemove { removeButton }
          if status.offersSetUp { setUpButton }
          if status.offersLeftoverRemoval { leftoverButton }
          if showsRecheck { recheckButton }
        }
      }
      if let operation = status.operation { operationView(operation) }
      if status.offersRemove || status.offersSetUp, meetingActive {
        // #4325: Remove and a download wait for an active meeting; the commands refuse too.
        note(MeetingDownloadAdmission.refusal)
      }
      // Rendered outside the state: a failed removal can change the state, and its reason
      // must stay (Codex 2c-r1 P2).
      if let removeNotice {
        Text(SpeechEngineSettingsView.removeNoticeText(removeNotice))
          .font(.stHelper)
          .foregroundStyle(.stWarning)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    // Leftover bytes are a disk fact: read again whenever this engine's install line changes.
    .task(id: status.install) { await library?.refreshLeftovers() }
    .confirmationDialog(
      Text(verbatim: pendingConfirmation?.title ?? ""),
      isPresented: Binding(
        get: { pendingConfirmation != nil }, set: { if !$0 { pendingConfirmation = nil } }),
      titleVisibility: .visible
    ) {
      Button(role: .destructive) {
        pendingConfirmation = nil
        remove()
      } label: {
        Text(SpeechEngineStatusCopy.removeButton)
      }
      Button(role: .cancel) {
        pendingConfirmation = nil
      } label: {
        Text(SpeechEngineStatusCopy.cancelButton)
      }
    } message: {
      Text(verbatim: pendingConfirmation?.message ?? "")
    }
  }

  // MARK: - Lines

  @ViewBuilder private func installLine(_ install: SpeechEngineStatus.Install) -> some View {
    switch install {
    case .checking:
      HStack(spacing: 6) {
        ProgressView().controlSize(.small)
        note(EngineSummaryCopy.checking)
      }
    case .ready:
      // "Model ready", or Whisper's "Getting the model ready" while dictation's engine warms it
      // (#1635: delivery ready means on disk; the load into memory takes about 30 seconds).
      // Only Whisper's row reads the warm state, so Parakeet's line never shows it.
      if ModelPreparingCopy.isPreparing(warmInFlight: whisperWarmInFlight) {
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text(ModelPreparingCopy.label(warmInFlight: whisperWarmInFlight))
            .font(.stHelper).foregroundStyle(.stTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear {
          // #1635: reported where the words entered the visible hierarchy, once per showing.
          if place == .dictationSummary {
            TelemetryService.shared.settingsModelPreparingImpression(
              engine: "whisper", reason: "engine_swap")
          }
        }
      } else {
        ProviderStatusChip(
          status: EngineSummaryPresentation.fastModelStatus(admitted: true),
          isHeadline: place == .dictationSummary)
      }
    case .notInstalled:
      ProviderStatusChip(
        status: ProviderStatus(label: SpeechEngineStatusCopy.notDownloaded, tone: .needsSetup),
        isHeadline: place == .dictationSummary)
    case .removing:
      HStack(spacing: 6) {
        ProgressView().controlSize(.small)
        note(SpeechEngineStatusCopy.removing)
      }
    }
  }

  /// The warm in flight as Whisper's row sees it: nil on Parakeet's row.
  private var whisperWarmInFlight: ASRBackendType? {
    switch engine {
    case .whisper: engineCoordinator?.status.warmInFlight?.family
    case .parakeet, .cohere: nil
    }
  }

  /// Parakeet's re-check stays beside a running operation; Whisper's waits for it to settle.
  private var recheckAlwaysShown: Bool { Self.recheckAlwaysShown(for: engine) }

  static func recheckAlwaysShown(for engine: ASRBackendType) -> Bool {
    switch engine {
    case .parakeet: true
    case .whisper, .cohere: false
    }
  }

  private var removeMapID: SettingsMapID? {
    switch engine {
    case .whisper: .whisperModelRemove
    case .parakeet, .cohere: nil
    }
  }

  private var setUpMapID: SettingsMapID? {
    switch engine {
    case .whisper: .whisperModelSetUp
    case .parakeet, .cohere: nil
    }
  }

  private var recheckMapID: SettingsMapID {
    switch engine {
    case .whisper, .cohere: .whisperModelRecheck
    case .parakeet: .transcriptionEngineRecheckFast
    }
  }

  @ViewBuilder private func operationView(_ operation: SpeechEngineStatus.Operation) -> some View {
    switch operation {
    case .working(let title, let detail, let fraction, let cancel):
      VStack(alignment: .leading, spacing: 4) {
        Text(title).settingsRowLabel()
        if let fraction {
          ProgressView(value: fraction)
            .progressViewStyle(.linear)
            .accessibilityLabel(Text(verbatim: title))
            .frame(maxWidth: 260)
        }
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          if let detail { Text(detail).settingsReadingCopy().lineLimit(2) }
          Spacer(minLength: 8)
          if let cancel { actionButton(SettingsItemCopy.Engine.fastCancel, primary: false, cancel) }
        }
      }
    case .paused(let title, let resume, let cancel):
      HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(title).settingsReadingCopy()
        Spacer(minLength: 8)
        if let cancel { actionButton(SettingsItemCopy.Engine.fastCancel, primary: false, cancel) }
        actionButton(
          onSelectEngine == nil
            ? SettingsItemCopy.Engine.fastResume : MeetingTranscriptionCopy.resumeAndUse,
          primary: true, resume)
      }
    case .failed(let title, let detail, let retry):
      VStack(alignment: .leading, spacing: 4) {
        Label(title, systemImage: "exclamationmark.triangle.fill")
          .font(.stHelper)
          .foregroundStyle(.stWarning)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          if let detail { Text(detail).settingsReadingCopy() }
          Spacer(minLength: 8)
          actionButton(SettingsItemCopy.Engine.fastTryAgain, primary: true, retry)
        }
      }
    }
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.stHelper).foregroundStyle(.stTextSecondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  // MARK: - Buttons

  private var removeButton: some View {
    // The approved label "Remove" (plan §3.8). The Settings search title stays "Remove Model"
    // (`SettingsItemCopy.Engine.whisperRemove`), so searches keep landing on this button.
    Button(action: requestRemove) {
      Text(SpeechEngineStatusCopy.removeButton).font(.stHelper)
        .settingsHoverQuiet(tint: .stError)
    }
    .controlSize(.small)
    .buttonStyle(.borderless)
    .foregroundStyle(.stError)
    .disabled(meetingActive)
    .mapRegistration(registers ? removeMapID : nil)
  }

  private var setUpButton: some View {
    Button(action: setUp) {
      EnviousButtonLabel(
        onSelectEngine == nil
          ? DictationSettingsCopy.Engine.setUpModel : MeetingTranscriptionCopy.setUpAndUse,
        size: .medium)
    }
    .settingsButton(.filled, shape: .roundedRect, size: .medium, isEnabled: !meetingActive)
    .mapRegistration(registers ? setUpMapID : nil)
  }

  private var leftoverButton: some View {
    Button(action: remove) {
      Text(SpeechEngineStatusCopy.removeLeftovers).font(.stHelper)
        .settingsHoverQuiet(tint: .stError)
    }
    .controlSize(.small)
    .buttonStyle(.borderless)
    .foregroundStyle(.stError)
    .disabled(meetingActive)
    .mapRegistration(nil)
  }

  private var recheckButton: some View {
    Button(action: recheck) {
      Image(systemName: "arrow.clockwise").settingsHoverQuiet().minimumHitRegion()
    }
    .buttonStyle(.borderless)
    .help(Text(recheckLabel))
    .accessibilityLabel(Text(recheckLabel))
    .mapRegistration(recheckMapID)
  }

  private var recheckLabel: LocalizedStringResource {
    switch engine {
    case .whisper, .cohere: SettingsItemCopy.Engine.whisperRecheck
    case .parakeet: EngineSummaryCopy.recheckFast
    }
  }

  private func actionButton(
    _ title: LocalizedStringResource, primary: Bool, _ owner: SpeechEngineStatus.Owner
  ) -> some View {
    Button {
      run(owner, cancel: !primary)
    } label: {
      EnviousButtonLabel(title, size: .medium)
    }
    .settingsButton(primary ? .filled : .quiet, shape: .roundedRect, size: .medium, isEnabled: true)
    .mapRegistration(registers ? Self.mapID(owner, cancel: !primary) : nil)
  }

  /// The Settings Map place each existing action already had on the Engine tab.
  private static func mapID(_ owner: SpeechEngineStatus.Owner, cancel: Bool) -> SettingsMapID? {
    switch owner {
    case .parakeetForeground, .parakeetUpgrade:
      cancel ? .fastModelCancelDownload : .fastModelResume
    case .parakeetRetry: cancel ? .fastModelCancelDownload : .fastModelTryAgain
    case .whisper: cancel ? .whisperModelCancelDownload : .whisperModelResume
    case .whisperDetect: .whisperModelTryAgain
    }
  }

  // MARK: - Commands

  private func requestRemove() {
    // The first other engine on this Mac, in the order the model list shows them.
    let otherInstalled = SpeechModelID.families.first {
      $0 != engine && library?.installedSnapshot($0) == true
    }
    if let confirmation = SpeechEngineStatus.removalConfirmation(
      engine: engine, dictationEngine: settings.selectedBackend,
      meetingEngine: settings.meetingTranscriptEngine.backendType,
      otherInstalled: otherInstalled)
    {
      pendingConfirmation = confirmation
    } else {
      remove()
    }
  }

  private func remove() {
    switch engine {
    case .parakeet: library?.removeParakeet()
    case .whisper: setup.whisperSetup.removeModel()
    case .cohere: break
    }
  }

  /// #5282: the press picks the engine at once; a refused request (delivery off, a claim
  /// refused, a cancel that outran it) puts the previous choice back unless a newer one landed.
  private func setUp() {
    guard !meetingActive else { return }
    let undo = onSelectEngine?()
    switch engine {
    case .parakeet: undoIfRefused(library?.installParakeet(), undo)
    case .whisper: undoIfRefused(setup.whisperSetup.downloadModel(), undo)
    case .cohere: undo?()
    }
  }

  private func undoIfRefused(
    _ request: Task<ParakeetDownloadAnswer, Never>?, _ undo: (@MainActor () -> Void)?
  ) {
    guard let undo else { return }
    guard let request else { return undo() }
    Task { if case .refused = await request.value { undo() } }
  }

  private func undoIfRefused(_ request: Task<Bool, Never>, _ undo: (@MainActor () -> Void)?) {
    guard let undo else { return }
    Task { if await request.value == false { undo() } }
  }

  private func recheck() {
    switch engine {
    case .parakeet: library?.invalidateParakeet()
    case .whisper: Task { await setup.whisperSetup.forceDetectState() }
    case .cohere: break
    }
  }

  private func run(_ owner: SpeechEngineStatus.Owner, cancel: Bool) {
    switch owner {
    case .parakeetForeground:
      if cancel {
        modelDelivery?.cancelParakeetDownload()
      } else {
        let undo = onSelectEngine?()
        undoIfRefused(modelDelivery?.resumeParakeetDownload(), undo)
      }
    case .parakeetUpgrade:
      if cancel {
        modelDelivery?.cancelParakeetUpgradeDownload()
      } else {
        let undo = onSelectEngine?()
        if let request = modelDelivery?.resumeParakeetUpgradeDownload() {
          undoIfRefused(request, undo)
        } else {
          undo?()
        }
      }
    case .parakeetRetry:
      if cancel {
        modelDelivery?.cancelParakeetDownload()
      } else {
        modelDelivery?.retryParakeetUpgradeAndWarm()
      }
    case .whisper:
      if cancel {
        setup.whisperSetup.cancelDownload()
      } else {
        let undo = onSelectEngine?()
        undoIfRefused(setup.whisperSetup.downloadModel(), undo)
      }
    case .whisperDetect:
      Task { await setup.whisperSetup.detectState() }
    }
  }
}

extension View {
  /// Registers the control's Settings Map place when it has one here; otherwise it takes none
  /// (the same control on a card or on EnviousMeet's tab).
  @ViewBuilder fileprivate func mapRegistration(_ id: SettingsMapID?) -> some View {
    if let id {
      self.settingsArrivalFocusControl().settingsMapRegistration(id)
    } else {
      self.settingsArrivalWithoutInheritedPlace()
    }
  }
}

/// #4578: the words of the shared engine status line and its confirm box.
enum SpeechEngineStatusCopy {
  static let notDownloaded = String(
    localized: "Not downloaded",
    comment: "Speech engine settings, engine card: this speech engine's model is not on this Mac.")
  static let removing = String(
    localized: "Removing model...",
    comment: "Speech engine settings: the speech model is being deleted from this Mac.")
  static let downloading = String(
    localized: "Downloading...",
    comment: "Speech engine settings, Whisper model: the current setup step.")
  static let paused = String(
    localized: "Download paused. Resume anytime.",
    comment: "Speech engine settings: a model download is paused and can be resumed.")
  static let somethingWentWrong = String(
    localized: "Something went wrong",
    comment: "Speech engine settings, Whisper model: checking or setting up the model failed.")
  static let removeLeftovers = LocalizedStringResource(
    "Remove leftover files",
    comment:
      "Speech engine settings, engine card: a removal stopped part-way and left model files on this Mac; this deletes them."
  )
  static let removeButton = LocalizedStringResource(
    "Remove", comment: "Speech engine settings, remove confirm box: deletes the speech model.")
  static let cancelButton = LocalizedStringResource(
    "Cancel", comment: "Speech engine settings, remove confirm box: keeps the speech model.")

  static func removeTitle(_ engine: String) -> String {
    String(
      localized: "Remove \(engine)?",
      comment: "Speech engine settings, remove confirm box title; the speech engine's name.")
  }

  static func dictationUntilChoose(other: String, engine: String) -> String {
    String(
      localized: "Dictation won't work until you choose \(other) or download \(engine) again.",
      comment:
        "Speech engine settings, remove confirm box: the removed engine is the dictation engine and the other engine is downloaded. First the other engine's name, then the removed one's."
    )
  }

  static let dictationUntilDownload = String(
    localized: "Dictation won't work until you download a speech engine again.",
    comment:
      "Speech engine settings, remove confirm box: the removed engine is the dictation engine and no other speech engine is downloaded."
  )

  static let meetingsUntilDownload = String(
    localized: "Meetings won't get a transcript until you download a speech engine again.",
    comment:
      "Speech engine settings, remove confirm box: the removed engine is the meeting engine and no other speech engine is downloaded."
  )
}
