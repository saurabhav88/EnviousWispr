import EnviousWisprCore
import EnviousWisprPipeline
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation

/// What happened during one Quick Add, as facts rather than as telemetry (#2381).
///
/// **Deliberately knows no vendor.** The coordinator emits these; a bridge maps them onto PostHog and
/// Sentry. Deleting that bridge leaves this feature working, silently, which is the test of whether
/// observability was bolted on or wired in.
enum QuickAddEvent: Equatable, Sendable {
  /// The panel opened. `refusal` nil means a selection was read.
  case opened(
    door: QuickAddDoor,
    refusal: SelectionReader.Refusal?,
    sourceBundleID: String?,
    heardScalarCount: Int,
    candidateCount: Int,
    preselected: Bool,
    topScore: Double?,
    /// HOW the text was obtained (#2465). Without it a support reader cannot tell an app that
    /// works from one that only works because we paid for it with the user's clipboard, and
    /// nobody can measure how large the fallback class actually is.
    acquired: SelectionAcquisition.Acquired,
    /// What the whole acquisition cost, nil when no fallback was attempted. The path alone cannot
    /// show a slow one.
    acquisitionMs: Int?,
    /// What became of the user's clipboard. A declined restore is the one outcome they would feel.
    clipboardRestore: SelectionAcquisition.ClipboardRestore,
    /// How long the shortcut keys took to come up in the fallback's wait (#2481), nil when no wait
    /// cleared. The number the next change to that cap will be tuned on.
    modifierReleaseMs: Int?,
    /// What the copy fallback's bring-back step found (#3986), nil when the ladder ended before it.
    bringBack: SelectionAcquisition.BringBack?)

  /// The panel closed, one way or another.
  case resolved(
    outcome: QuickAddOutcome,
    usedSearch: Bool,
    candidateRank: Int?,
    targetKind: QuickAddTargetKind?,
    elapsedMilliseconds: Int,
    /// The kind the write stored, read from that write's own result (#5075). Nil on every outcome
    /// that stored no spelling.
    saveKind: QuickAddPanelModel.SaveKind?)

  /// Something failed in a way support would need to see. Never user content.
  case failed(stage: String, reason: String)
}

/// Which door the user came through.
enum QuickAddDoor: String, Equatable, Sendable, CaseIterable {
  case hotkey
  /// The status-item menu (#2412).
  case menuBar
}

/// How the panel ended. A closed set, so a new ending cannot inherit another's name.
enum QuickAddOutcome: String, Equatable, Sendable, CaseIterable {
  /// The user accepted a ranked row.
  case accepted
  /// The user accepted a row they had searched for.
  case acceptedAfterSearch = "accepted_after_search"
  /// The user chose to create a new word.
  case createdNew = "created_new"
  /// Escape, clicking away, or closing the panel.
  case cancelled
  /// The word already carried this spelling, so there was nothing to write.
  case alreadySaved = "already_saved"
}

/// What one Quick Add write did, read from that write's own transaction (#5075).
enum QuickAddSaveResult: Equatable, Sendable {
  /// The spelling is stored, as this kind.
  case saved(confirmedKind: QuickAddPanelModel.SaveKind)
  /// The word already had the spelling, so nothing was written and its kind is unchanged.
  case alreadyHad
  /// Nothing the person asked for was stored. Carries the user-facing reason.
  case refused(String)
}

/// What kind of library entry the user accepted onto.
enum QuickAddTargetKind: String, Equatable, Sendable, CaseIterable {
  case userWord = "user_word"
  /// A shipped pack term, which is CONVERTED to a user-owned override before writing.
  case packTerm = "pack_term"
}

/// Drives one Quick Add from a keypress to a written word (#2381).
///
/// **Orchestration only.** It does not own the window, does not rank, does not read Accessibility, and
/// does not know what PostHog is. Every one of those is a collaborator, which is what makes this the
/// piece you can read to find out what the feature DOES.
@MainActor
final class QuickAddCoordinator {

  /// Everything this needs from the rest of the app, as functions rather than objects.
  ///
  /// Not ceremony: the alternative is a coordinator holding the words coordinator, the pack manager,
  /// the ranker and the panel host, which is four objects' worth of API surface reachable from a limb
  /// and the shape `keep-central-types-thin` refuses. It also makes every branch below testable
  /// without a window, a words file, or a real selection.
  struct Environment {
    /// Returns false when the words file could not be re-read. The panel then says so rather than
    /// ranking a stale snapshot.
    var refreshWords: @MainActor () async -> Bool
    var userWords: () -> [CustomWord]
    var packTerms: () -> [CustomWord]
    /// "Fix words it learned", read once per panel when it opens (#5075, founder decision 3).
    var selfLearningOn: @MainActor () -> Bool
    /// Persist a word and CONFIRM the spelling is on it afterwards, as the kind asked for.
    ///
    /// The spelling is a separate parameter rather than read off `word.aliases.last`, because the
    /// postcondition would then depend on the caller having appended last — a fact no signature
    /// states and one edit could change without anything failing.
    var saveWord:
      @MainActor (CustomWord, String, QuickAddPanelModel.SaveKind) async -> QuickAddSaveResult
    /// Move the panel to its compose stage, where the user authors the word by hand.
    ///
    /// **Takes no spelling, and that is the whole shape of the #2391 fix.** It used to present a
    /// SwiftUI `.sheet` seeded with the heard spelling — which presented NOTHING, because the panel
    /// refuses main status and AppKit refuses `beginSheet` on such a window, silently. The word is
    /// now assembled by the panel model, which already holds the heard spelling, so there is no
    /// second copy of it to hand anywhere and no second place that could disagree about trimming.
    var beginNewWord: () -> Void
    var emit: (QuickAddEvent) -> Void
    /// Injected so elapsed time is measurable without waiting.
    var now: () -> Date = Date.init
  }

  private var environment: Environment
  private let ranker = QuickAddRanker()

  init(environment: Environment) {
    self.environment = environment
  }

  /// Supply the create-new entry point after construction.
  ///
  /// Needed because the object that owns the live panel is the one that BUILDS this coordinator, so
  /// it cannot capture itself while doing so. Kept to this one seam rather than making the whole
  /// environment mutable: everything else is known at construction, and a settable environment is an
  /// invitation to change the rules at runtime.
  func setBeginNewWord(_ begin: @escaping () -> Void) {
    environment.beginNewWord = begin
  }

  /// One Quick Add invocation, from either door.
  ///
  /// Returns the panel model to present. **It no longer returns nil for a refusal, and the
  /// distinction is the whole point:** a `failed` event is a fact about a dashboard, and the review
  /// that caught the accept path reporting success without telling anyone caught this one branch
  /// over. A shortcut that emits telemetry and shows nothing is indistinguishable from a shortcut
  /// that is not registered.
  /// Where `begin` gets the selection: an acquisition somebody else already performed, carried
  /// through as-is (#2465). Both doors run the ladder before a panel exists — the shortcut because
  /// the fallback has to await a synthetic Copy, the menu because its read happened while the menu
  /// was open, at the one moment the answer was about the user's document rather than us.
  func begin(door: QuickAddDoor, selection outcome: SelectionAcquisition.Outcome) async
    -> QuickAddPanelModel?
  {
    let startedAt = environment.now()

    // `.result` is carried UNTOUCHED. It is already a classified outcome, and re-reading it here
    // would both repeat a stalled read without the caller's cap and, once #2413 lands, risk
    // answering "EnviousWispr is in front" — true by then, and about the wrong subject.
    //
    // **The bundle id comes off the same outcome since #2465, and that is a fix rather than
    // tidying.** It used to be a live `frontmostBundleID()` read taken here. For the menu door that
    // can be WRONG — a later read samples a later moment, and the comments here once said the
    // frontmost app at click time was us (measured false for Chrome and Finder, 2026-10-23, #3986) — and
    // after the shortcut door's asynchronous wait it can be wrong too. An acquisition already knows which application
    // answered, from the sample its own read used, so it carries it. Found by local Codex review,
    // round 2.
    var selection = outcome.result
    let bundleID = outcome.context.bundleIdentifier

    // Refresh before ranking, every invocation. A sibling instance or the Settings window can have
    // changed the library since launch, and ranking a stale snapshot offers words that no longer
    // exist and hides ones that do.
    //
    // A failure REPLACES the selection rather than returning nil. Whatever was selected is now
    // unrankable, so the panel opens on the stated reason like any other refusal — which is what
    // §3 requires and what returning nil silently did not do.
    if await !environment.refreshWords() {
      environment.emit(.failed(stage: "refresh", reason: "words_unreadable"))
      selection = .refused(.wordsUnavailable)
    }

    let heard: String
    let refusal: SelectionReader.Refusal?
    switch selection {
    case .text(let text):
      heard = text
      refusal = nil
    case .noSelection:
      heard = ""
      // No selection is not an error and not a success: the read SUCCEEDED and there was nothing to
      // read. It reaches the panel as the refusal meaning "you have not told me anything yet", the
      // panel states it, and the by-hand route is the only control that can do anything without a
      // heard word.
      //
      // **This used to be `.selectionUnavailable`, whose sentence names TERMINALS and accuses the
      // frontmost app of withholding a selection.** Pressing the shortcut having highlighted nothing
      // is the likeliest way to reach a refusal at all, so the commonest case got a confident
      // diagnosis of an app that had done nothing wrong instead of "select a word first".
      refusal = .nothingSelected
    case .refused(let reason):
      heard = ""
      refusal = reason
    }

    // Each rank or search reads the user words ONCE and hands the panel that read with its rows
    // (#5075), so the panel judges a row's Self-Learning or Hard swap choice by the word the row
    // came from, never by a later read.
    let model = QuickAddPanelModel(
      heard: heard,
      refusal: refusal,
      selfLearningOn: environment.selfLearningOn(),
      rankHeard: { [ranker, environment] heardString in
        let words = environment.userWords()
        return .init(
          ranking: ranker.rank(
            heard: heardString, userWords: words, packTerms: environment.packTerms()),
          userWords: words)
      },
      searchLibrary: { [ranker, environment] query, heardString in
        let words = environment.userWords()
        return .init(
          ranking: ranker.search(
            query: query, heard: heardString, userWords: words,
            packTerms: environment.packTerms()),
          userWords: words)
      })

    // HELD, not emitted. `opened` names an event the user can see, so it fires when a panel is
    // actually on screen — see `didOpen(_:)`. Emitting it here made presentation failure the one
    // remaining way to leave an open with nothing to resolve it, and it is the only such path that
    // cannot report a reason of its own.
    pendingOpen[ObjectIdentifier(model)] =
      .opened(
        door: door,
        refusal: refusal,
        sourceBundleID: bundleID,
        // The LENGTH, never the text. `CLAUDE.md` puts the privacy boundary at the network and the
        // test is whether user content crosses it; a character count is shape.
        heardScalarCount: heard.unicodeScalars.count,
        candidateCount: model.ranking.candidates.count,
        preselected: model.ranking.preselectedID != nil,
        topScore: model.ranking.topScore,
        acquired: outcome.acquired,
        acquisitionMs: outcome.acquisitionMs,
        clipboardRestore: outcome.clipboardRestore,
        modifierReleaseMs: outcome.modifierReleaseMs,
        bringBack: outcome.bringBack)

    self.startedAt[ObjectIdentifier(model)] = startedAt
    return model
  }

  /// The panel is on screen. Emits the held `opened` event.
  ///
  /// Split from `begin` so the funnel counts panels rather than attempts: one `opened`, one
  /// `resolved`, and no way to have the first without the second.
  func didOpen(_ model: QuickAddPanelModel) {
    guard let event = pendingOpen.removeValue(forKey: ObjectIdentifier(model)) else { return }
    environment.emit(event)
  }

  /// The panel could NOT be shown. Discards the held `opened` and reports why.
  ///
  /// Never a `resolved`: nothing opened, so there is nothing to resolve, and inventing an outcome
  /// here would put a phantom row in the denominator of every rate computed from this funnel.
  func failedToOpen(_ model: QuickAddPanelModel) {
    pendingOpen[ObjectIdentifier(model)] = nil
    startedAt[ObjectIdentifier(model)] = nil
    environment.emit(.failed(stage: "present", reason: "unmeasurable_panel"))
  }

  /// What accepting a row actually did, which is not always what the row promised.
  ///
  /// **Three cases rather than an optional message, because the caller now has to SAY what
  /// happened.** The panel confirms a save before it leaves (#2391 §1), and the confirmation is a
  /// claim: `"clawwed" added to Claude` is false when the word already carried that spelling and
  /// nothing was written.
  ///
  /// The caller cannot work this out for itself. `candidate.alreadyHasHeardSpelling` is a fact about
  /// the ranking taken when the panel OPENED, and the panel is persistent — the whole reason the
  /// already-has question is asked of the live word below. A confirmation composed from the snapshot
  /// would be the same stale-read defect the accept path has now produced three times, arriving
  /// through the sentence written to reassure the user.
  ///
  /// The canonical rides along for the same reason: the user can have renamed the word in Settings
  /// while the panel sat open, and naming the snapshot's spelling would confirm a word that no
  /// longer exists under that name.
  enum AcceptResult: Equatable, Sendable {
    /// The spelling was written onto this word.
    case saved(word: String)
    /// The live word already carried the spelling, so nothing was written and nothing needed to be.
    case alreadyHad(word: String)
    /// The library refused. Carries the user-facing reason; the panel stays open.
    case refused(String)
  }

  /// The user accepted a row.
  ///
  /// **Returns what happened, and `.refused` is what tells the caller it may NOT dismiss.**
  /// `saveWord` can refuse for reasons that have nothing to do with this feature — the stored-value
  /// character policy, the 512-scalar ceiling, a words file that will not write — and dismissing
  /// regardless is a panel reporting success for a word that was never saved. The sibling path
  /// through Create already had this shape; this one did not.
  @discardableResult
  func accept(
    _ candidate: QuickAddRanker.Candidate, kind requestedKind: QuickAddPanelModel.SaveKind,
    from model: QuickAddPanelModel
  ) async -> AcceptResult {
    let usedSearch = model.isSearching
    let rank = model.ranking.candidates.firstIndex { $0.id == candidate.id }

    // **`kind` comes from the RESOLVED target, not from `candidate.isPackTerm`**, and this is the
    // third and last member of the class rounds four and six each found one of: a decision in this
    // function reading a value captured when the panel was RANKED rather than when Return was
    // pressed. Enumerated rather than waited for — `model.isSearching` is live, `rank` is a fact
    // about the ranking shown and is correctly a snapshot, and `spellingToWrite` is the user's
    // selection rather than library state and must NOT be re-read. That leaves this one.
    //
    // A pack term the user overrode while the panel sat open resolves to `.live`, so a USER word is
    // written while the snapshot still says pack. `pack_term` is a claim about what was written, so
    // reporting it there is a metric asserting the opposite of what happened.
    var word: CustomWord
    let kind: QuickAddTargetKind
    let library = environment.userWords()
    switch CustomWordSaveHelper.quickAddTarget(
      for: candidate, in: library, packTerms: environment.packTerms)
    {
    case .override(let converted):
      word = converted
      kind = .packTerm
    case .live(let current):
      word = current
      kind = .userWord
    case .gone:
      environment.emit(.failed(stage: "save", reason: "target_gone"))
      return .refused(QuickAddPanelCopy.wordNoLongerExists)
    }

    // **ONE already-has question, asked of the LIVE word, and it replaces a guard that ran BEFORE
    // the resolver on `candidate.alreadyHasHeardSpelling`.** That flag is a fact about the ranking
    // taken when the panel opened, and the panel is persistent, so it is wrong in BOTH directions by
    // the time Return is pressed: the library can have GAINED the spelling (appending again stores
    // it twice and reports success) or LOST it (the user removed that alias in Settings, and the
    // panel then reports "already saved" about a spelling that is no longer there, having written
    // nothing).
    //
    // The first version of this fix kept the snapshot guard and added a live check below it, which
    // closed only the gained direction — the snapshot guard runs FIRST, so `alreadyHasHeardSpelling
    // == true` returned before the resolver could ever load the current entry. `fix-the-path-that-
    // runs-first`, inside the fix for a defect of the same family, one round later.
    //
    // The flag stays on `Candidate` and the VIEW still reads it: dimming a row and choosing a header
    // are display, and display from the ranking is what the user is looking at. The DECISION is live.
    // **The CANONICAL counts as already covering the spelling, not just the aliases.** A word whose
    // canonical IS the selected text is covered by it; appending it again stores the canonical as an
    // alias of itself and reports `"Codex" added to Codex` — a false sentence over a junk write.
    // Reachable two ways: the word is renamed in Settings while the panel sits open, or the user
    // types past the already-covered notice, comes back to the list and selects the same row.
    //
    // This is the ranker's question (`QuickAddRanker` seeds `alreadyHasHeardSpelling` from the
    // canonical before reading aliases) and the compose path's rule (`draftWord` drops a
    // self-alias). Three sites, one rule — it was two out of three.
    guard !QuickAddRanker.covers(model.spellingToWrite, on: word) else {
      finish(model, .alreadySaved, usedSearch: usedSearch, rank: rank, kind: kind, saveKind: nil)
      return .alreadyHad(word: word.canonical)
    }
    // The kind captured at Return, re-checked against the LIVE word and library (#5075). The panel
    // judged the row by the word it was ranked from, so this differs only when the library changed
    // between then and now: a hard swap asked for on a word the app has since created is stored as
    // Self-Learning, and a Self-Learning save the checker could never act on is stored as a hard
    // swap, quietly in both cases, since no other kind works there.
    let storedKind = QuickAddPanelModel.SaveKind.storable(
      requestedKind, on: word,
      checkerCanAct: LearnedWordCandidates.checkerWouldAsk(
        about: model.spellingToWrite, for: word.canonical, in: library))
    word.aliases.append(model.spellingToWrite)
    if storedKind == .selfLearning { word.learnedAliases.append(model.spellingToWrite) }

    let confirmedKind: QuickAddPanelModel.SaveKind
    switch await environment.saveWord(word, model.spellingToWrite, storedKind) {
    case .saved(let confirmed):
      confirmedKind = confirmed
    case .alreadyHad:
      // The locked write found the spelling already stored. Nothing was written.
      finish(model, .alreadySaved, usedSearch: usedSearch, rank: rank, kind: kind, saveKind: nil)
      return .alreadyHad(word: word.canonical)
    case .refused(let message):
      // `reason` stays a fixed token, never the message: the message is authored for a human and
      // can quote what they selected, which is the one thing telemetry may not carry.
      environment.emit(.failed(stage: "save", reason: "refused"))
      // **DELIBERATELY NOT A RESOLUTION, and the outcome member it used to emit is gone.** A refused
      // write leaves the panel OPEN — that is the whole point of the fix that introduced it — so the
      // invocation has not ended and the user can still succeed or give up. Resolving here emitted
      // `write_failed` and then a second `resolved` when they did either, which is two terminal
      // events for one open. `resolved` means ENDED; the refusal is reported by the `failed` event
      // above, which is what that channel is for.
      return .refused(message)
    }
    finish(
      model, usedSearch ? .acceptedAfterSearch : .accepted,
      usedSearch: usedSearch, rank: rank, kind: kind, saveKind: confirmedKind)
    return .saved(word: word.canonical)
  }

  /// A notice opened on one specific word. If that word no longer covers the selection,
  /// bring back the list and let the user continue instead of resolving the panel.
  func finishSearchableNotice(_ model: QuickAddPanelModel) -> Bool {
    guard model.isShowingSearchableNotice else { return false }
    guard let row = model.ranking.preselected else {
      model.reopenSearchableNotice()
      return false
    }
    let target = CustomWordSaveHelper.quickAddTarget(
      for: row, in: environment.userWords(), packTerms: environment.packTerms)
    let word: CustomWord?
    switch target {
    case .live(let current), .override(let current): word = current
    case .gone: word = nil
    }
    guard let word, word.canonical == row.word.canonical,
      QuickAddRanker.covers(model.spellingToWrite, on: word)
    else {
      model.reopenSearchableNotice()
      return false
    }
    didFindAlreadySaved(model, usedSearch: false)
    return true
  }

  /// An enabled pack can already handle every spelling in the compose draft.
  /// Drafts without a spelling still create the personal entry the user asked for.
  /// As on the accept-row path, coverage leaves the existing spelling's mode in place.
  func coveringPackTerm(for draft: CustomWord, in library: [CustomWord]) -> CustomWord? {
    guard !draft.aliases.isEmpty else { return nil }
    let overridden = Set(library.map(\.id))
    let key = CustomWordEditRequest.persistenceKey
    let packs = environment.packTerms()
    let draftKey = key(draft.canonical)
    let matching = packs.filter { !overridden.contains($0.id) && key($0.canonical) == draftKey }
    guard !matching.isEmpty else { return nil }
    let lookups = WordCorrector.buildLookups(words: library + packs)
    let corrector = WordCorrector()
    return matching.first { pack in
      let packLookups = WordCorrector.buildLookups(words: [pack])
      return draft.aliases.allSatisfy { spelling in
        guard QuickAddRanker.covers(spelling, on: pack) else { return false }
        // The pack can preserve punctuation around the correction. Compare what
        // that pack alone would deliver with what the whole dictionary delivers.
        let expected = corrector.correct(spelling, using: packLookups).corrected
        return expected != spelling && corrector.correct(spelling, using: lookups).corrected == expected
      }
    }
  }

  /// The user chose to create a new word. **Moves the panel to its compose stage and resolves
  /// NOTHING.**
  ///
  /// Emitting `createdNew` here counted an intention as an outcome: backing out of composing leaves
  /// the panel up, and cancelling the panel then emitted a SECOND resolved event for one open. The
  /// funnel is one `opened` and one `resolved`, and a rate computed over a denominator that
  /// double-counts is worse than no rate.
  ///
  /// Takes the model it does nothing with, deliberately: every other outcome on this type is
  /// reported against the panel the user was looking at, and a signature that quietly stopped
  /// naming one would be the only place a reader has to check which panel is meant.
  func createNew(from model: QuickAddPanelModel) {
    _ = model
    environment.beginNewWord()
  }

  /// The sheet saved, and the word is confirmed present. Called by the caller that checked.
  ///
  /// Takes `usedSearch` rather than a model because the panel may already be gone — the sheet
  /// outlives it in at least one ordering — and an `if let model` at the call site made a CONFIRMED
  /// save emit nothing at all, which is the funnel hole this whole split exists to close.
  ///
  /// `saveKind` is the kind the add's receipt confirmed on the stored word, nil when the word was
  /// created with no spelling (#5075).
  func didCreateNew(
    _ model: QuickAddPanelModel, usedSearch: Bool, saveKind: QuickAddPanelModel.SaveKind?
  ) {
    finish(model, .createdNew, usedSearch: usedSearch, rank: nil, kind: nil, saveKind: saveKind)
  }

  /// Nothing was written and nothing needed to be.
  ///
  /// **Two callers, one fact.** Create's canonical was already in the library and already carried
  /// every spelling the user kept, so `CustomWordsManager.add` wrote nothing; or the panel opened
  /// onto a word that already knows the selection and the user let the notice fade (#2391 §3).
  ///
  /// A separate entry point rather than a flag on `didCreateNew`, because the two differ in the one
  /// way the funnel cares about: whether a word was created. `alreadySaved` is not new vocabulary
  /// for this — it already means "the word carried this spelling, so there was nothing to write",
  /// and it is the same fact arriving through the other doors.
  func didFindAlreadySaved(_ model: QuickAddPanelModel, usedSearch: Bool) {
    finish(model, .alreadySaved, usedSearch: usedSearch, rank: nil, kind: nil, saveKind: nil)
  }

  /// Escape, clicking away, or the panel closing.
  func cancel(from model: QuickAddPanelModel) {
    finish(model, .cancelled, usedSearch: model.isSearching, rank: nil, kind: nil, saveKind: nil)
  }

  // MARK: - Internals

  /// When each open invocation started, by panel (#4086). Per panel: a save now finishes
  /// after an await, so an earlier panel's answer can arrive while a later panel is open,
  /// and it must resolve its own invocation, never the later one.
  private var startedAt: [ObjectIdentifier: Date] = [:]

  /// The `opened` event for each panel that has been built and not yet shown.
  private var pendingOpen: [ObjectIdentifier: QuickAddEvent] = [:]

  private func finish(
    _ model: QuickAddPanelModel, _ outcome: QuickAddOutcome, usedSearch: Bool, rank: Int?,
    kind: QuickAddTargetKind?, saveKind: QuickAddPanelModel.SaveKind?
  ) {
    // **A SECOND RESOLUTION IS REFUSED, LOUDLY, rather than substituted for.** The old
    // `startedAt ?? environment.now()` invented a start time for an invocation that had already
    // ended, which is what let one open produce two terminal events with plausible elapsed times on
    // both. Removing the reason (above) and removing the possibility are different jobs: this is the
    // second, and it reports rather than swallows, because a silent drop is how the funnel would
    // come to disagree with reality without anyone learning why.
    guard let started = startedAt.removeValue(forKey: ObjectIdentifier(model)) else {
      environment.emit(.failed(stage: "resolve", reason: "double_resolution"))
      return
    }
    environment.emit(
      .resolved(
        outcome: outcome, usedSearch: usedSearch, candidateRank: rank, targetKind: kind,
        elapsedMilliseconds: elapsed(since: started), saveKind: saveKind))
  }

  private func elapsed(since start: Date) -> Int {
    Int((environment.now().timeIntervalSince(start) * 1000).rounded())
  }
}
