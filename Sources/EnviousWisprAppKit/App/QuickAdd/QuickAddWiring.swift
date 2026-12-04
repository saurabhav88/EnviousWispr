import AppKit
import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import SwiftUI

/// Everything Quick Add needs to actually run, in ONE object (#2381).
///
/// **One stored property in the composition root, not four.** The way to keep a group of
/// collaborators in one slot of `WisprBootstrapper` is a nested type — the same pattern `RecordingLockedAccess` and
/// `SparkleUpdaterFactory` use. It is also what keeps the deletability property honest: removing this
/// feature is three directories, one property, and one call.
///
/// This is composition, not behaviour. Every decision lives in the coordinator; this decides only who
/// holds whom and who is told about what.
@MainActor
final class QuickAddWiring {

  private let coordinator: QuickAddCoordinator
  /// #2455 C3: was `= QuickAddPanelHost()`, a stored-property initializer. The
  /// host now requires its presentation seams, which only the composition root
  /// has, so it is constructed in `init` from what is passed down. That is the
  /// point rather than an inconvenience: a default-constructible host is one a
  /// test can build with the real desktop attached.
  private let panelHost: QuickAddPanelHost
  private let hotkeyService: HotkeyService
  private let customWords: CustomWordsCoordinator
  /// Read at the moment of each invocation rather than frozen, because Quick Add has no session to
  /// freeze it into: the setting governs the very next press.
  private let settings: SettingsManager

  /// Whether an acquisition is in flight (#2465).
  ///
  /// **`notAlreadyOpen` cannot see one, and that is the whole reason this exists.** Acquisition
  /// became asynchronous when it gained a step that waits for the user's modifiers to come up and
  /// then for an app to answer a Copy — a few hundred milliseconds during which no panel exists, so
  /// every "is the panel up" check says no. A second shortcut press inside that window would start a
  /// second ladder, and two ladders would each take the clipboard over and each restore, with the
  /// loser putting back a board the winner had already moved on from.
  private var isAcquiring = false

  /// How long a confirmation stays up after Return. The founder's number: *"fade away by itself
  /// after two seconds"*.
  private static let noticeSeconds: Double = 2

  /// How long the opened-onto-a-covered-word notice stays up.
  ///
  /// Longer than the confirmation, and for a reason rather than for feel: that notice ASKS
  /// something. The user has to read it, decide whether the ranking was right about them, and reach
  /// for the search field if it was not. A confirmation asks nothing — it reports a decision the
  /// user already made — so it can be as brief as it is legible.
  private static let searchableNoticeSeconds: Double = 3

  /// The pending fade. Cancelled by anything that takes the panel down first, so a stale timer can
  /// never resolve or dismiss the NEXT invocation.
  private var noticeDismissal: Task<Void, Never>?

  /// The panel currently up, if any. Held because the coordinator's outcome calls need the model the
  /// user was actually looking at, and a second invocation must reuse rather than stack.
  private var activeModel: QuickAddPanelModel?

  init(
    hotkeyService: HotkeyService,
    customWords: CustomWordsCoordinator,
    packManager: VocabularyPackManager,
    presentationEffects: DesktopPresentationEffects,
    settings: SettingsManager
  ) {
    // FIRST, before anything else in this initializer: the host was previously a
    // stored-property initializer, which ran before every line here. Constructing
    // it first keeps that ordering.
    self.panelHost = QuickAddPanelHost(presenter: presentationEffects.panels)
    self.hotkeyService = hotkeyService
    self.customWords = customWords
    self.settings = settings
    self.coordinator = QuickAddCoordinator(
      environment: QuickAddCoordinator.Environment(
        refreshWords: { await customWords.refreshFromDiskIfPossible() },
        userWords: { customWords.customWords },
        packTerms: { packManager.enabledPackTerms() },
        selfLearningOn: { settings.fixLearnedWords },
        saveWord: { word, spelling, kind in
          await customWords.saveConfirmingSpelling(word, carrying: spelling, kind: kind)
        },
        beginNewWord: {},
        emit: QuickAddTelemetryBridge.handler))

    // Assigned AFTER init rather than captured during it. `self` does not exist while the
    // coordinator is being built, and Swift says so; a placeholder that stayed would be a
    // Create-a-new-word button that renders, records its outcome, and opens nothing.
    //
    // **Which is what shipped, for a different reason, and is what #2391 fixes.** The placeholder
    // was replaced correctly and the mechanism it was replaced with could not work: a SwiftUI
    // `.sheet` over a panel that refuses main status presents nothing, silently. The button ran its
    // action, set its binding, and changed no pixel.
    coordinator.setBeginNewWord { [weak self] in
      self?.activeModel?.beginComposing()
    }
  }

  /// Install both doors.
  func install() {
    hotkeyService.onQuickAdd = { [weak self] in self?.beginFromHotkey() }
    panelHost.onDismiss = { [weak self] in self?.panelDismissed() }
    // Escape means "back to the list" while composing and "close" otherwise, and only the model
    // knows which. A missing wire here dismisses, which is the shipped behaviour rather than a trap.
    panelHost.shouldConsumeCancel = { [weak self] in self?.activeModel?.consumeCancel() ?? false }
  }

  // MARK: - The two doors

  /// The shortcut. Acquires BEFORE any panel exists, which is what keeps the answer about the
  /// user's own application rather than about ours.
  ///
  /// **Asynchronous since #2465, and the alternative was worse.** The clipboard fallback waits for
  /// the user's own shortcut modifiers to come up and then for the target app to answer a Copy.
  /// Doing that synchronously would block the main actor for a couple of hundred milliseconds on
  /// exactly the gesture whose whole promise is that it does not interrupt you. Nothing activates us
  /// during the await, so the ordering the door depends on is unchanged.
  private func beginFromHotkey() {
    // **`isAcquiring` is asked FIRST, and the order is not stylistic.** `notAlreadyOpen()` has side
    // effects: it raises the panel and cancels a pending fade. Asking it while a ladder is already
    // running would cancel a confirmation the user is still reading, on a press we are about to
    // ignore anyway.
    guard !isAcquiring, notAlreadyOpen() else { return }
    isAcquiring = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.isAcquiring = false }
      let outcome = await SelectionAcquisition.acquire(
        fallbackEnabled: self.settings.quickAddClipboardFallback, environment: .live)
      // Re-asked after the await: the user may have opened the panel another way while we waited.
      guard self.notAlreadyOpen() else { return }
      self.present(await self.coordinator.begin(door: .hotkey, selection: outcome))
    }
  }

  /// The status-item menu. Separate from the hotkey path because the menu already read the
  /// selection while it was open.
  ///
  /// **Takes the reading rather than reading it here, and that is the whole point of the door.** The
  /// menu is rendered while the user's own application is still frontmost — measured, twice — so the
  /// read happens there, at the one moment the answer is about their document. Reading it from this
  /// side would run after the click, a later moment than the row the user chose was drawn from.
  ///
  /// **Since #2465 it may also fall back, and the plan said this was impossible until it was
  /// measured.** The synchronous constraint binds the menu's RENDER, not its click, and the chord is
  /// aimed at the remembered pid. In the measured cases a status-item click kept the user's app in
  /// front (Chrome, Finder, 2026-10-23, #3986); when it is not in front, the ladder's step 2a brings it back, because a
  /// background app copies nothing. So the two doors give the same answer through the same
  /// mechanism, rather than needing copy to explain why they differ.
  func beginFromMenuBar(
    selection: SelectionReader.Result,
    context: SelectionReader.AcquisitionContext
  ) {
    // **`isAcquiring` is asked FIRST, and the order is not stylistic.** `notAlreadyOpen()` has side
    // effects: it raises the panel and cancels a pending fade. Asking it while a ladder is already
    // running would cancel a confirmation the user is still reading, on a press we are about to
    // ignore anyway.
    guard !isAcquiring, notAlreadyOpen() else { return }
    // **The menu's own outcome is carried through, refusal included.** This used to pass the text
    // and let nil stand for "refused", which made `begin` read AGAIN — without the menu's cap, so a
    // stalled Accessibility provider stalled the panel instead of the menu, and the bound that let
    // the menu open bought nothing. Cloud review, PR #2427.
    //
    // Re-reading is also wrong on its own terms here: a live read after the click samples a later
    // moment than the row the user chose. The carried outcome stays authoritative; the one
    // exception is a `noFocusedElement` refusal, which `SelectionAcquisition` re-reads bounded by
    // the same per-operation cap and only from the same sampled app (#3986: Electron apps hide
    // their focus while any status-item menu is open).
    isAcquiring = true
    Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.isAcquiring = false }
      let outcome = await SelectionAcquisition.acquire(
        following: selection, context: context,
        fallbackEnabled: self.settings.quickAddClipboardFallback, environment: .live)
      guard self.notAlreadyOpen() else { return }
      self.present(await self.coordinator.begin(door: .menuBar, selection: outcome))
    }
  }

  /// Whether a new capture may start at all.
  ///
  /// **Pressing the shortcut again while the panel is up is an ordinary thing to do** — the user is
  /// not sure it fired — and without this it started a SECOND capture whose frontmost application is
  /// our own panel. The new read finds no selection, so the word the user actually selected is
  /// replaced by a refusal, the first `opened` event never resolves, and the funnel gains an open it
  /// can never close.
  ///
  /// **The "doing nothing is correct" half of this rested on a premise that a later fix removed.**
  /// It read: the panel dismisses itself when it resigns key, so a visible panel is a FOCUSED panel
  /// and there is nothing to raise. `windowDidResignKey` is now deliberately a no-op — because
  /// treating focus loss as a dismissal cancelled the panel 339 ms after opening — so a panel can now
  /// be visible and NOT key. In that state every later hotkey and Services invocation returned false
  /// here and did nothing at all: no raise, no new capture, no reason given.
  ///
  /// Two correct fixes composing into a defect neither had alone, which is why the reason is written
  /// down beside the code rather than in the commit that changed the other one.
  ///
  /// Raising rather than re-capturing is deliberate. The panel already holds a selection the user
  /// made; a second press is "I am not sure that fired", and answering it by throwing away their
  /// word to read whatever is frontmost NOW — which is our own panel — is the defect this guard was
  /// added to prevent in the first place.
  /// #4532: Quick Add is reading a selection or its panel is up (it may hold an unsaved word).
  var isOpen: Bool { isAcquiring || activeModel != nil || panelHost.isVisible }

  private func notAlreadyOpen() -> Bool {
    guard
      Self.mayBeginCapture(
        panelVisible: panelHost.isVisible, hasLiveInvocation: activeModel != nil)
    else {
      panelHost.raise()
      return false
    }
    // Replacing a fading confirmation rather than raising it means its timer must not survive to
    // dismiss the panel the new capture is about to fill.
    noticeDismissal?.cancel()
    noticeDismissal = nil
    return true
  }

  /// What a VoiceOver user must HEAR when the panel changes what it is telling them, or nil when
  /// the panel is asking rather than telling.
  ///
  /// **One derivation, so the two channels cannot disagree.** It returns the string the view
  /// renders — not a paraphrase — because a spoken confirmation that differs from the visible one is
  /// two answers to "what happened", and the blind user has no way to notice.
  ///
  /// A write failure outranks a notice. They are mutually exclusive today (`showNotice` clears the
  /// failure), and stating the order closes the case rather than leaving it to that invariant.
  package static func announcement(
    notice: QuickAddPanelModel.Notice?, writeFailure: String?
  ) -> String? {
    if let writeFailure { return QuickAddPanelCopy.writeFailure(writeFailure) }
    if let notice { return QuickAddPanelCopy.notice(notice) }
    return nil
  }

  /// Speak the panel's current message, if it has one.
  ///
  /// **`.accessibilityLabel` is not this.** A label names an element when it is VISITED; every
  /// message this panel shows is a dynamic status change, and two of the three vanish on a timer
  /// while focus is somewhere else entirely — the terminal confirmation deliberately releases focus,
  /// and the searchable notice gives it to the search field rather than to the sentence.
  private func speak(_ model: QuickAddPanelModel) {
    guard let text = Self.announcement(notice: model.notice, writeFailure: model.writeFailure)
    else { return }
    OverlayDirector.postAnnouncement(.medium(text))
  }

  /// Whether a fresh capture may start.
  ///
  /// **A confirmation fading out is NOT a live panel, and treating it as one costs the user their
  /// next word.** `conclude` clears `activeModel` because the invocation has already resolved; the
  /// window then stays up for two seconds carrying `"clawwed" added to Claude`. Inside that window
  /// the visibility test alone raises the confirmation and refuses the capture — which from the
  /// user's side is the shortcut not firing, on the second word they try to add in a row. Adding two
  /// words in a row is the ordinary way to use this feature, so the window is not rare.
  ///
  /// Split out for the same reason `newWordResult` was: the version inline could not be tested, and
  /// the state it gets wrong is one no test could reach. Two Bools, because those are the only two
  /// facts the decision turns on and naming them is what makes the case above statable at all.
  /// What a finished Quick Add save does next (#4086). The save outlives its panel, so the
  /// answer depends on whether the person still has that panel open.
  package enum SaveCompletion: Equatable {
    /// The panel is open: show the result, or keep the draft and the error for a retry.
    case present
    /// The panel was closed and the save was refused: end its invocation as cancelled,
    /// once. A success already ended it inside the save.
    case resolveCancelled
    /// The panel was closed and the save succeeded: nothing more to do or show.
    case nothing
  }

  /// One table for every Quick Add save, Accept and Create alike.
  package static func saveCompletion(panelOpen: Bool, refused: Bool) -> SaveCompletion {
    if panelOpen { return .present }
    return refused ? .resolveCancelled : .nothing
  }

  /// Applies `saveCompletion` for `model`. The identity check keeps a closed panel's answer
  /// away from whatever panel is up now.
  private func handleCompletion(of model: QuickAddPanelModel, refused: Bool) -> SaveCompletion {
    let completion = Self.saveCompletion(panelOpen: activeModel === model, refused: refused)
    if completion == .resolveCancelled { coordinator.cancel(from: model) }
    return completion
  }

  package static func mayBeginCapture(panelVisible: Bool, hasLiveInvocation: Bool) -> Bool {
    guard panelVisible else { return true }
    return !hasLiveInvocation
  }

  private func present(_ model: QuickAddPanelModel?) {
    guard let model else {
      // The coordinator already reported why. Nothing to show is not silence.
      return
    }
    activeModel = model
    // A previous invocation's fade must not reach this panel.
    noticeDismissal?.cancel()
    noticeDismissal = nil
    let shown = panelHost.present(
      QuickAddPanelView(
        model: model,
        onAccept: { [weak self] candidate, kind in
          self?.accept(candidate, kind: kind, model: model)
        },
        onCreateNew: { [weak self] in self?.createNew(model: model) },
        onCreate: { [weak self] word in self?.createWord(word, model: model) },
        onCancel: { [weak self] in self?.cancel(model: model) }))

    // The host refuses to present a panel it could not measure, because an unmeasurable panel is an
    // invisible window that reports success. Clearing `activeModel` matters as much as the event:
    // a stale model here is what a later dismiss would resolve, attributing a cancel to an open that
    // never happened.
    guard shown else {
      activeModel = nil
      coordinator.failedToOpen(model)
      return
    }
    coordinator.didOpen(model)
    // Opened onto a word that already knows this spelling: the panel says so and fades, unless the
    // user types (#2391 §3).
    if model.isShowingSearchableNotice {
      speak(model)
      scheduleSearchableNoticeFade(for: model)
    }
  }

  // MARK: - Outcomes

  /// Confirm what happened, then leave. A refused write leaves the panel up carrying the reason —
  /// the same rule `saveNewWord` below already followed.
  ///
  /// **The confirmation exists because failure was handled better than success (#2391 §1).** A
  /// refusal kept the panel open and stated why; a save called `dismiss()` and that was the entire
  /// behaviour. So the user learned more from failing than from succeeding, on a feature whose whole
  /// promise is that succeeding is invisible — what they were told would happen only shows up in a
  /// future dictation.
  ///
  /// The sentence is composed from what the coordinator REPORTS, never from the row the user
  /// clicked: the row is a snapshot taken when the panel opened, and the panel is persistent.
  ///
  /// The save is a dictionary command (#4086) and the panel stays usable while it runs. A
  /// second Return while one save is in flight does nothing.
  private func accept(
    _ candidate: QuickAddRanker.Candidate, kind: QuickAddPanelModel.SaveKind,
    model: QuickAddPanelModel
  ) {
    let id = ObjectIdentifier(model)
    guard !saving.contains(id) else { return }
    saving.insert(id)
    model.noteSaving(true)
    Task { @MainActor [weak self] in
      defer { model.noteSaving(false) }
      guard let self else { return }
      defer { self.saving.remove(id) }
      await self.finishAccept(candidate, kind: kind, model: model)
    }
  }

  /// Panels with a Quick Add save in flight, from either route. Per panel: a save still
  /// running for a closed panel does not block the next one.
  private var saving: Set<ObjectIdentifier> = []

  private func finishAccept(
    _ candidate: QuickAddRanker.Candidate, kind: QuickAddPanelModel.SaveKind,
    model: QuickAddPanelModel
  ) async {
    // One dictionary command (#4086): resolving the row's word, the already-has check and the
    // write all see the library after every earlier save, so a word deleted or changed by a
    // save still queued is never judged from the list as it was.
    let result = await customWords.performAction(
      closing: .refused(CustomWordsCoordinator.quittingMessage)
    ) { [self] in
      let result = await coordinator.accept(candidate, kind: kind, from: model)
      if case .refused(let message) = result { _ = customWords.notSaved(message) }
      return result
    }
    let refused: Bool
    if case .refused = result { refused = true } else { refused = false }
    guard handleCompletion(of: model, refused: refused) == .present else { return }
    switch result {
    case .refused(let message):
      model.noteWriteFailure(message)
      speak(model)
    case .saved(let word):
      conclude(model, .saved, spelling: model.spellingToWrite, word: word)
    case .alreadyHad(let word):
      conclude(model, .nothingToAdd, spelling: model.spellingToWrite, word: word)
    }
  }

  /// The invocation is over. Say what happened, hand the keyboard back, and fade.
  ///
  /// **`activeModel` is cleared FIRST, and that is what makes the beat safe.** The coordinator has
  /// already resolved; leaving the model live would let the fade — or an Escape during it — report a
  /// SECOND outcome for one open, which the double-resolution guard would then record as a defect
  /// rather than as the ordinary thing the user just did.
  ///
  /// Focus goes back before the panel does. The user has already returned to their sentence, and a
  /// key-capable panel that lingers for two seconds eats the first letters of their next word — a
  /// confirmation that costs a keystroke is worse than no confirmation, which is what nearly sent
  /// this to the dictation overlay instead of the panel.
  private func conclude(
    _ model: QuickAddPanelModel, _ kind: QuickAddPanelModel.Notice.Kind, spelling: String,
    word: String
  ) {
    activeModel = nil
    model.showNotice(kind, spelling: spelling, word: word)
    speak(model)
    noticeDismissal?.cancel()
    noticeDismissal = Task { [weak self] in
      try? await Task.sleep(for: .seconds(Self.noticeSeconds))
      guard !Task.isCancelled else { return }
      self?.dismiss()
    }
  }

  /// Fade the opened-onto-a-covered-word notice, resolving it as the non-event it is.
  ///
  /// **This one HAS to resolve, and the shipped `cancelled` would have been wrong.** Nothing was
  /// written, but the user did not abandon anything either — there was nothing to abandon. The
  /// funnel already has the word for it.
  ///
  /// Re-checked at fire time rather than cancelled on every keystroke: the user can type, which
  /// returns the panel to its full list and makes this invocation live again. One guard beats a
  /// cancellation the model would have to remember to request.
  private func scheduleSearchableNoticeFade(for model: QuickAddPanelModel) {
    noticeDismissal?.cancel()
    noticeDismissal = Task { [weak self] in
      try? await Task.sleep(for: .seconds(Self.searchableNoticeSeconds))
      guard !Task.isCancelled, let self else { return }
      // Let an earlier queued Undo publish before checking the live spelling.
      let checked = await self.customWords.performAction(closing: false) { [weak self] in
        if let self, self.activeModel === model, self.coordinator.finishSearchableNotice(model) {
          self.dismiss()
        }
        return true
      }
      if !checked, self.activeModel === model, model.isShowingSearchableNotice {
        // Quit refused the check. Keep the panel usable if the quit is later cancelled.
        model.reopenSearchableNotice()
      }
    }
  }

  private func createNew(model: QuickAddPanelModel) {
    // NOT dismissed: composing is a STAGE of this panel now, so tearing it down would take the
    // field the user is about to type into with it.
    coordinator.createNew(from: model)
  }

  /// The user pressed Return on the compose field.
  ///
  /// **A refusal keeps the panel up carrying the reason**, exactly as the accept route does — which
  /// is the rule the sheet route already followed and the one thing worth preserving from it.
  private func createWord(_ word: CustomWord, model: QuickAddPanelModel) {
    let id = ObjectIdentifier(model)
    guard !saving.contains(id) else { return }
    saving.insert(id)
    model.noteSaving(true)
    Task { @MainActor [weak self] in
      defer { model.noteSaving(false) }
      guard let self else { return }
      defer { self.saving.remove(id) }
      await self.finishCreateWord(word, model: model)
    }
  }

  private func finishCreateWord(_ word: CustomWord, model: QuickAddPanelModel) async {
    // Read LIVE rather than captured at present time. The old capture existed because the sheet
    // outlived the panel in at least one ordering; a stage of the panel cannot, and the honest
    // answer to "did the ranking need rescuing" is the state the user was in when they committed.
    let result = await saveNewWord(word, model: model, usedSearch: model.isSearching)
    guard handleCompletion(of: model, refused: result.isRefused) == .present else { return }
    switch result {
    case .refused(let message):
      model.noteWriteFailure(message)
      speak(model)
    case .created(let canonical, _):
      // **Composed from the WORD THAT WAS WRITTEN, never from the selection.** Selecting a word that
      // is already spelled correctly and authoring it is an ordinary thing to do: `draftWord`
      // correctly declines to store a word as an alias of itself, so nothing is attached — and
      // choosing the sentence by "was the selection non-empty" then said `"Claude" added to Claude`
      // about an add that did not happen. Third instance on this branch of a sentence composed from
      // a neighbouring value instead of from what the write path reports.
      let attached = word.aliases.first ?? ""
      conclude(
        model, attached.isEmpty ? .created : .saved, spelling: attached, word: canonical)
    case .alreadyComplete(let canonical):
      conclude(model, .nothingToAdd, spelling: model.spellingToWrite, word: canonical)
    case .alreadyPresent(let canonical):
      // Split by OUTCOME rather than by re-testing the spelling here, which is the same rule the
      // confirmation follows: the sentence is composed from what the write path REPORTS. There is no
      // mishearing to name in this cell by construction, so `X already knows ""` cannot arise.
      conclude(model, .alreadyInWords, spelling: "", word: canonical)
    }
  }

  /// Only a LIVE invocation can be cancelled.
  ///
  /// **The close control stays on screen underneath a confirmation, deliberately** — dismissing the
  /// beat early is a reasonable thing to want — and `conclude` has already resolved by then. Without
  /// this the button emits a SECOND terminal event for one open, which the coordinator reports as
  /// `double_resolution`: a defect that never reaches the screen and quietly disagrees with the
  /// funnel.
  ///
  /// Identity, not a Bool: the captured `model` belongs to the panel this button was built for, and
  /// a later invocation reusing the panel must not have its outcome cancelled by a stale closure.
  private func cancel(model: QuickAddPanelModel) {
    // A panel closed while its save runs is resolved by that save, its one terminal outcome.
    if activeModel === model, !saving.contains(ObjectIdentifier(model)) {
      coordinator.cancel(from: model)
    }
    dismiss()
  }

  /// The panel went away on its own — Escape, or the user clicking elsewhere.
  private func panelDismissed() {
    guard let model = activeModel else { return }
    activeModel = nil
    // A save still running resolves this invocation itself (#4086).
    guard !saving.contains(ObjectIdentifier(model)) else { return }
    coordinator.cancel(from: model)
  }

  /// The edit sheet's Save. Routed through the SAME authority every other write uses, so its
  /// validation, its error message and its change notification are the ones the rest of the app
  /// already relies on — a second write path here would be a second set of rules.
  ///
  /// **Returns what happened rather than dismissing**, because the caller now has a sentence to
  /// say and cannot say it from a nil. Taking the panel down here would also mean the confirmation
  /// had nowhere to appear.
  ///
  /// **A nil return from `add` is not proof the word was saved, and this is the second time that
  /// assumption cost this feature a false success.** `CustomWordsManager.add` RETURNS silently,
  /// without throwing, when the canonical already exists case-insensitively — three lines below its
  /// own comment explaining that it throws precisely so a silent return cannot dismiss a sheet on a
  /// nil error. It also has a branch that restores a deleted built-in, which discards the aliases
  /// the user typed. Both end as: sheet closes, panel closes, nothing saved.
  ///
  /// So this asserts the OUTCOME rather than the call's return value — the word is there and it
  /// carries the spellings the user kept — which is the one check that covers both branches and any
  /// third one nobody has found yet. Since #5075 that outcome is read from the add's own receipt
  /// (`newWordResult`), never from the published list.
  enum NewWordSaveResult: Equatable, Sendable {
    var isRefused: Bool {
      if case .refused = self { return true }
      return false
    }

    /// The word is in the library and it was not there before. `saveKind` is the kind the receipt
    /// confirmed on its spelling, nil when it was created with none (#5075).
    case created(canonical: String, saveKind: QuickAddPanelModel.SaveKind?)
    /// The canonical was already there and already carried every spelling the user kept.
    case alreadyComplete(canonical: String)
    /// The canonical was already there and there was no spelling to attach, so nothing was written
    /// and nothing needed to be — and unlike `refused`, there is nothing the user can DO about it.
    ///
    /// **Its own case rather than either neighbour, and both alternatives were tried.** It was
    /// `refused`, which is honest about the write and wrong about the panel: only the invocation
    /// that opened WITHOUT a readable selection can reach this cell, and that panel's ranking is
    /// empty and its search field disabled, so the refusal's copy sent the user to a list that
    /// cannot exist. Folding it into `alreadyComplete` fixes that and retires a distinction a review
    /// round established — that cell has no spelling to confirm, so `alreadyComplete`'s
    /// postcondition is vacuous there, which is the whole reason it was split out.
    case alreadyPresent(canonical: String)
    /// Nothing was written and the user did not get what they asked for.
    case refused(String)
  }

  ///
  /// One dictionary command (#4086): the before-snapshot, the add and the checks see one
  /// library, with no other command in between.
  private func saveNewWord(_ word: CustomWord, model: QuickAddPanelModel, usedSearch: Bool) async
    -> NewWordSaveResult
  {
    await customWords.performAction(
      closing: .refused(CustomWordsCoordinator.quittingMessage)
    ) { [self] in
      let result = await saveNewWordInsideAction(word, model: model, usedSearch: usedSearch)
      // Decided here, inside the command, so a Quit waiting on it stops and the panel keeps
      // the word the person typed.
      if case .refused(let message) = result { _ = customWords.notSaved(message) }
      return result
    }
  }

  private func saveNewWordInsideAction(
    _ word: CustomWord, model: QuickAddPanelModel, usedSearch: Bool
  ) async
    -> NewWordSaveResult
  {
    let library = customWords.customWords
    let word = Self.liveComposeDraft(word, library: library)
    let creation: CustomWordsCoordinator.QuickAddCreation
    if let pack = coordinator.coveringPackTerm(for: word, in: library) {
      creation = .alreadyThere(pack)
    } else {
      creation = await customWords.addReportingCreation(word)
    }
    let result = Self.newWordResult(creation, draft: word)
    switch result {
    case .created(_, let saveKind):
      coordinator.didCreateNew(model, usedSearch: usedSearch, saveKind: saveKind)
    case .alreadyComplete, .alreadyPresent:
      // NOT `didCreateNew`. Nothing was created, so counting one puts a write that did not happen in
      // the numerator of every rate computed off this funnel — and `alreadySaved` already means
      // exactly this, on the accept route, for exactly this reason.
      coordinator.didFindAlreadySaved(model, usedSearch: usedSearch)
    case .refused:
      break
    }
    return result
  }

  /// The draft as it can be stored NOW (#5075): a Self-Learning spelling the word check could no
  /// longer act on, because the library gained a word it holds while the panel was open, is stored
  /// as a hard swap, quietly, as the accept route does. A hard swap draft is kept as it is.
  static func liveComposeDraft(_ draft: CustomWord, library: [CustomWord]) -> CustomWord {
    guard let spelling = draft.learnedAliases.first,
      !LearnedWordCandidates.checkerWouldAsk(about: spelling, for: draft.canonical, in: library)
    else { return draft }
    var stored = draft
    stored.learnedAliases = []
    return stored
  }

  /// Whether the compose save produced the word the user asked for, read from the add's own
  /// receipt (#5075).
  ///
  /// **The receipt, not the list.** The old version snapshotted the list before the write and read
  /// it again after, to tell "created" from "was already there". The store already knows under its
  /// lock: an uncommitted add means the canonical was there (`add` writes nothing for a duplicate),
  /// a commit under the draft's own id means this add created it. A deleted built-in cannot be
  /// restored by this command. A pack already carrying the draft is also an existing word.
  ///
  /// **A Bool was the wrong return type before, and still is**: an existing canonical that already
  /// carries every spelling the user kept is not a creation (nothing was written, so the funnel must
  /// not count a `created_new`) and not a refusal either (refusing would tell the user to add a
  /// spelling the word already has). Hence the already-there cells below.
  static func newWordResult(
    _ creation: CustomWordsCoordinator.QuickAddCreation, draft word: CustomWord
  ) -> NewWordSaveResult {
    switch creation {
    case .refused(let message):
      return .refused(message)
    case .created(let stored):
      // The kind the person chose rides on the draft; the stored word must carry exactly it, by
      // the same check the accept route confirms with. A word created with no spelling has none
      // to confirm.
      var confirmed: QuickAddPanelModel.SaveKind?
      if let asked = word.aliases.first {
        confirmed = QuickAddPanelModel.SaveKind.stored(asked, on: stored)
        guard confirmed == (word.learnedAliases.isEmpty ? .hardSwap : .selfLearning) else {
          return .refused(QuickAddPanelCopy.newWordNotSaved)
        }
      }
      return .created(canonical: stored.canonical, saveKind: confirmed)
    case .alreadyThere(let stored):
      // Blank rows are ordinary trimming, not a lost edit — the editor leaves them behind. A
      // NON-blank spelling that vanished is the lie worth catching, and it outranks everything
      // below: a spelling the user typed that is not on the word is a lost edit, whatever else is
      // true.
      let kept = word.aliases
        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      guard kept.allSatisfy({ QuickAddRanker.covers($0, on: stored) }) else {
        return .refused(QuickAddPanelCopy.newWordAlreadyExists(canonical: stored.canonical))
      }
      // **The guard above is vacuous when there is nothing to confirm**, which is why the
      // no-spelling cell is its own outcome: Quick Add opened without a readable selection has no
      // heard spelling, `kept` is empty, and `alreadyComplete`'s postcondition would confirm
      // nothing. See `NewWordSaveResult.alreadyPresent`.
      return kept.isEmpty
        ? .alreadyPresent(canonical: stored.canonical)
        : .alreadyComplete(canonical: stored.canonical)
    }
  }

  private func dismiss() {
    activeModel = nil
    noticeDismissal?.cancel()
    noticeDismissal = nil
    panelHost.dismiss()
  }
}
