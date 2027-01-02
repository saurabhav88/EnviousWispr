import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit
import EnviousWisprAppKitTestSupport

// MARK: - Test plumbing

extension LearnedCorrectionCoordinator {
  /// The click's claim followed by the write: the two steps `LearnedCorrectionOverlayPresenter`
  /// runs, kept as one call so tests that only care about the write's outcome stay short. A nil
  /// claim reports `.stale`, which is what the removed combined entry point returned for it.
  @discardableResult
  func undoThroughClaim(pillID: UUID) async -> UndoOutcome {
    guard let record = claimUndo(pillID: pillID) else { return .stale }
    return await performUndo(record: record, pillID: pillID)
  }
}

// MARK: - Doubles

@MainActor
final class LearnedTelemetrySpy: LearnedCorrectionTelemetrySink {
  enum Event: Equatable {
    case added(T.AddedState, T.LearnVia)
    case undoShown
    case undone(T.UndoKind, T.UndoOutcome, T.LearnVia, T.UndoMemory?)
    case saveFailed(T.SaveFailure)
    case refusedByUser(T.RefusalSource, T.UndoMemory)
  }
  private(set) var events: [Event] = []
  func learnAdded(state: T.AddedState, via: T.LearnVia) { events.append(.added(state, via)) }
  func learnUndoShown() { events.append(.undoShown) }
  func learnUndone(kind: T.UndoKind, outcome: T.UndoOutcome, via: T.LearnVia, memory: T.UndoMemory?) {
    events.append(.undone(kind, outcome, via, memory))
  }
  func learnSaveFailed(reason: T.SaveFailure) { events.append(.saveFailed(reason)) }
  func learnRefusedByUser(source: T.RefusalSource, result: T.UndoMemory) {
    events.append(.refusedByUser(source, result))
  }
}

@MainActor
final class LearnedPresenterSpy: LearnedCorrectionPresenting {
  enum Call: Equatable {
    case show(LearnedCorrectionPillModel)
    case undone(UUID)
    case error(LearnedCorrectionSaveError)
    case undoError(UUID)
    case close(UUID)
  }
  private(set) var calls: [Call] = []
  /// Every pill shown, in order (the watcher tests read this).
  var offers: [LearnedCorrectionPillModel] {
    calls.compactMap {
      if case .show(let pill) = $0 { return pill }
      return nil
    }
  }
  var onOffer: ((LearnedCorrectionPillModel) -> Void)?
  func show(pill: LearnedCorrectionPillModel) {
    calls.append(.show(pill))
    onOffer?(pill)
  }
  func showUndone(pillID: UUID) { calls.append(.undone(pillID)) }
  func showError(_ error: LearnedCorrectionSaveError) { calls.append(.error(error)) }
  func showUndoError(_ error: LearnedCorrectionUndoError) { calls.append(.undoError(error.pillID)) }
  func close(pillID: UUID) { calls.append(.close(pillID)) }
}

/// A scripted library. Every write lands on `userWords` the way the manager
/// would persist it (aliases trimmed, marks a subset), unless scripted to
/// refuse (`saveRefusal` ...) or to lie (`silent` ...: report success, write
/// nothing).
@MainActor
final class LearnedLibraryFake {
  var userWords: [CustomWord] = []
  var packTerms: [CustomWord] = []
  /// Built-ins the user deleted, by canonical, with the built-in's value.
  var deletedBuiltins: [CustomWord] = []
  var saveRefusal: String?
  var removeRefusal: String?
  var updateRefusal: String?
  var removeOverrideRefusal: String?
  var redeleteRefusal: String?
  var restoreFails = false
  var silentSave = false
  var silentRemove = false
  var silentUpdate = false
  /// Runs once, at the start of the first `save`, after the coordinator
  /// resolved its target: the race window.
  var beforeWrite: (() -> Void)?
  /// Holds the next dictionary command at its start, the way an earlier command in
  /// the real queue does (#4086). Taken once.
  var holdNextAction: (@MainActor () async -> Void)?
  /// Refuses every dictionary command, the way Quit does once it has started (#4086).
  var refuseActions = false
  /// Dictionary commands started (held or refused ones included).
  private(set) var performs = 0
  /// Dictionary commands finished (refused ones included).
  private(set) var finishedPerforms = 0
  private var reads = 0
  private(set) var saves: [(CustomWord, String)] = []
  private(set) var removes: [UUID] = []
  private(set) var overrideRemoves: [UUID] = []
  private(set) var updates: [CustomWord] = []
  private(set) var redeletes: [UUID] = []

  private func persist(_ word: CustomWord) -> CustomWord {
    var out = word
    out.aliases = word.aliases.map { $0.trimmingCharacters(in: .whitespaces) }
    out.learnedAliases = out.aliases.filter { word.learnedAliases.contains($0) }
    return out
  }

  var access: LearnedCorrectionVocabularyAccess {
    LearnedCorrectionVocabularyAccess(
      userWords: { [unowned self] in
        self.reads += 1
        return self.userWords
      },
      packTerms: { [unowned self] in self.packTerms },
      save: { [unowned self] word, _ in
        let race = self.beforeWrite
        self.beforeWrite = nil
        race?()
        // The spelling the learn appended is the word's last alias.
        self.saves.append((word, word.aliases.last ?? ""))
        if let refusal = self.saveRefusal { return .refused(refusal) }
        if self.silentSave { return .notApplied }
        let persisted = self.persist(word.ownedByUser())
        if let i = self.userWords.firstIndex(where: { $0.id == word.id }) {
          let before = self.userWords[i]
          self.userWords[i] = persisted
          return .saved(before: before, after: persisted)
        }
        self.userWords.append(persisted)
        return .saved(before: nil, after: persisted)
      },
      remove: { [unowned self] id, _ in
        self.removes.append(id)
        if let refusal = self.removeRefusal { return .failed(refusal) }
        if self.silentRemove { return .applied }
        guard self.userWords.contains(where: { $0.id == id }) else { return .notApplied }
        self.userWords.removeAll { $0.id == id }
        return .applied
      },
      update: { [unowned self] word, _ in
        self.updates.append(word)
        if let refusal = self.updateRefusal { return .failed(refusal) }
        if self.silentUpdate { return .applied }
        if let i = self.userWords.firstIndex(where: { $0.id == word.id }) {
          self.userWords[i] = self.persist(word.ownedByUser())
        }
        return .applied
      },
      removeOverride: { [unowned self] id, _ in
        self.overrideRemoves.append(id)
        if let refusal = self.removeOverrideRefusal { return .failed(refusal) }
        // The override goes; the built-in shows again as it shipped.
        guard let i = self.userWords.firstIndex(where: { $0.id == id }) else { return .notApplied }
        let canonical = self.userWords[i].canonical
        if let builtin = CustomWordsManager.builtinDefaults.first(where: {
          $0.word.canonical == canonical
        }) {
          self.userWords[i] = builtin.word
        } else {
          self.userWords.remove(at: i)
        }
        return .applied
      },
      restoreBuiltinAndLearn: { [unowned self] canonical, alias in
        if self.restoreFails { return .failed }
        guard
          let i = self.deletedBuiltins.firstIndex(where: {
            $0.canonical.caseInsensitiveCompare(canonical) == .orderedSame
          })
        else { return .notFound }
        let builtin = self.deletedBuiltins.remove(at: i)
        var override = builtin.ownedByUser()
        override.aliases.append(alias)
        override.learnedAliases.append(alias)
        let persisted = self.persist(override)
        self.userWords.append(persisted)
        return .restored(
          RestoredBuiltinLearnOutcome(
            preState: .deletedBuiltin(id: builtin.id), word: persisted, words: self.userWords))
      },
      redeleteRestoredBuiltin: { [unowned self] id, _ in
        self.redeletes.append(id)
        if let refusal = self.redeleteRefusal { return .failed(refusal) }
        guard let i = self.userWords.firstIndex(where: { $0.id == id }) else { return .notApplied }
        self.userWords.remove(at: i)
        // The tombstone is back: the built-in is deleted again, as it shipped.
        if let builtin = CustomWordsManager.builtinDefaults.first(where: { $0.word.id == id }) {
          self.deletedBuiltins.append(builtin.word)
        }
        return .applied
      },
      classify: { _ in .person },
      perform: { [unowned self] action in
        self.performs += 1
        defer { self.finishedPerforms += 1 }
        let hold = self.holdNextAction
        self.holdNextAction = nil
        await hold?()
        guard !self.refuseActions else { return }
        await action()
      })
  }
}

// MARK: - Suite

/// A judged fix is saved at once, proven on disk, offered with Undo for one
/// pill, and put back exactly or not at all (#996, 2026-09-21 plan §3.1
/// steps 8 and 10).
@MainActor
@Suite("Learned correction coordinator: save now, exact Undo (#996)", .tags(.productOutcome))
struct LearnedCorrectionCoordinatorTests {
  typealias T = TelemetryService.LearnFromEditsTelemetry

  struct Fixture {
    let library: LearnedLibraryFake
    let telemetry: LearnedTelemetrySpy
    let presenter: LearnedPresenterSpy
    let coordinator: LearnedCorrectionCoordinator
    let ids: [UUID]
    let memory: LearnMemory
  }

  private static let learnedAt = Date(timeIntervalSince1970: 1_800_000_000)

  private func fixture(ids: [UUID] = (0..<8).map { _ in UUID() }) -> Fixture {
    let library = LearnedLibraryFake()
    let telemetry = LearnedTelemetrySpy()
    let presenter = LearnedPresenterSpy()
    var remaining = ids
    let memory = LearnMemory.forTests()
    let coordinator = LearnedCorrectionCoordinator(
      vocabulary: library.access, memory: memory, telemetry: telemetry, now: { Self.learnedAt },
      makeID: { remaining.isEmpty ? UUID() : remaining.removeFirst() })
    coordinator.attach(presenter: presenter)
    return Fixture(
      library: library, telemetry: telemetry, presenter: presenter, coordinator: coordinator,
      ids: ids, memory: memory)
  }

  private func shown(_ f: Fixture) -> LearnedCorrectionPillModel? {
    for call in f.presenter.calls.reversed() {
      if case .show(let pill) = call { return pill }
    }
    return nil
  }

  // MARK: Save

  @Test(
    "an existing user word gains the sound-alike, marked as learned; the pill says updated and Undo restores the exact pre-save word"
  )
  func existingWordSaveAndUndo() async throws {
    let f = fixture()
    let saira = CustomWord(canonical: "Saira", aliases: ["sarah"], category: .person, priority: 2)
    f.library.userWords = [saira]

    let outcome = await f.coordinator.learn(
      original: "sara", corrected: "Saira", expectedTarget: .existingWord(saira.id))
    let pill = try #require(shown(f))
    #expect(outcome == .learned(pill))
    #expect(pill.kind == .updated && pill.canonical == "Saira" && pill.wordID == saira.id)
    let live = try #require(f.library.userWords.first { $0.id == saira.id })
    #expect(live.aliases == ["sarah", "sara"] && live.learnedAliases == ["sara"])
    #expect(live.learnedAt == nil && live.priority == 2, "the rest of the word is untouched")
    #expect(f.telemetry.events == [.added(.existingWord, .judge)])
    let record = try #require(f.coordinator.undoRecord)
    #expect(record.preSave == saira && record.postSave == live && record.operation == .updated)

    await #expect(await f.coordinator.undoThroughClaim(pillID: pill.id) == .undone)
    #expect(f.library.userWords == [saira], "exact pre-save word")
    #expect(
      f.telemetry.events.suffix(2) == [
        .undone(.updated, .undone, .judge, .watching), .refusedByUser(.undo, .watching),
      ])
    #expect(f.presenter.calls.last == .undone(pill.id))
    #expect(f.coordinator.undoRecord == nil)
  }

  @Test(
    "a live built-in gains the sound-alike as a user override; Undo removes the override without deleting the built-in"
  )
  func liveBuiltinSaveAndUndo() async throws {
    let f = fixture()
    let github = try #require(CustomWordsManager.builtinDefaults.first { $0.id == "github" }?.word)
    f.library.userWords = [github]
    let outcome = await f.coordinator.learn(
      original: "git-hub", corrected: "GitHub", expectedTarget: .existingWord(github.id))
    let pill = try #require(shown(f))
    #expect(outcome == .learned(pill) && pill.kind == .updated)
    let live = try #require(f.library.userWords.first { $0.id == github.id })
    #expect(live.source == .user && live.aliases == ["git hub", "get hub", "git-hub"])
    #expect(live.learnedAliases == ["git-hub"])
    await #expect(await f.coordinator.undoThroughClaim(pillID: pill.id) == .undone)
    #expect(f.library.overrideRemoves == [github.id] && f.library.removes.isEmpty, "no tombstone")
    #expect(f.library.userWords == [github], "the built-in shows again as it shipped")
  }

  @Test(
    "a pack term becomes a user override carrying the pack's id; Undo removes the override so the pack term shows again"
  )
  func packOverrideSaveAndUndo() async throws {
    let f = fixture()
    let pack = CustomWord(canonical: "Tuist", aliases: ["twist"], category: .brand, source: .pack)
    f.library.packTerms = [pack]

    let outcome = await f.coordinator.learn(
      original: "to-ist", corrected: "Tuist", expectedTarget: .existingWord(pack.id))
    let pill = try #require(shown(f))
    #expect(outcome == .learned(pill) && pill.kind == .updated)
    let live = try #require(f.library.userWords.first { $0.id == pack.id })
    #expect(live.source == .user && live.aliases == ["twist", "to-ist"])
    #expect(live.learnedAliases == ["to-ist"])
    #expect(f.telemetry.events == [.added(.packOverride, .judge)])
    #expect(f.coordinator.undoRecord?.preSave == nil)

    await #expect(await f.coordinator.undoThroughClaim(pillID: pill.id) == .undone)
    #expect(f.library.userWords.isEmpty && f.library.removes == [pack.id])
    #expect(
      f.telemetry.events.suffix(2) == [
        .undone(.updated, .undone, .judge, .watching), .refusedByUser(.undo, .watching),
      ])
  }

  @Test("a learn Quit refuses is not reported as blocked: nothing written, no pill (#4086)")
  func learnRefusedByQuitIsNotBlocked() async {
    let f = fixture()
    f.library.refuseActions = true
    let outcome = await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    #expect(outcome == .noLongerWanted)
    #expect(f.library.saves.isEmpty && f.presenter.offers.isEmpty && f.telemetry.events.isEmpty)
  }

  @Test(
    "a new word is created with one learned sound-alike, learnedAt, the classified category and the allocated id; the pill says added; Undo removes it"
  )
  func newWordSaveAndUndo() async throws {
    let f = fixture()
    let outcome = await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    let pill = try #require(shown(f))
    #expect(outcome == .learned(pill) && pill.kind == .added && pill.canonical == "Kwmala")
    let live = try #require(f.library.userWords.first)
    #expect(live.id == f.ids[0] && pill.id == f.ids[1], "word id then pill id, both allocated")
    #expect(live.aliases == ["kumala"] && live.learnedAliases == ["kumala"])
    #expect(live.learnedAt == Self.learnedAt && live.category == .person && live.source == .user)
    #expect(f.telemetry.events == [.added(.newWord, .judge)])
    #expect(f.coordinator.undoRecord?.operation == .added)

    await #expect(await f.coordinator.undoThroughClaim(pillID: pill.id) == .undone)
    #expect(f.library.userWords.isEmpty)
    #expect(
      f.telemetry.events.suffix(2) == [
        .undone(.added, .undone, .judge, .watching), .refusedByUser(.undo, .watching),
      ])
  }

  @Test("a deleted built-in is restored and learned in one step; Undo deletes it again exactly")
  func deletedBuiltinRestoreAndRedelete() async throws {
    let f = fixture()
    let github = try #require(CustomWordsManager.builtinDefaults.first { $0.id == "github" }?.word)
    f.library.deletedBuiltins = [github]

    let outcome = await f.coordinator.learn(original: "git-hub", corrected: "GitHub", expectedTarget: .newWord)
    let pill = try #require(shown(f))
    #expect(outcome == .learned(pill) && pill.kind == .updated && pill.wordID == github.id)
    let live = try #require(f.library.userWords.first { $0.id == github.id })
    #expect(
      live.source == .user && live.aliases.last == "git-hub" && live.learnedAliases == ["git-hub"])
    #expect(live.learnedAt == nil, "the user brought it back, they did not create it")
    #expect(f.telemetry.events == [.added(.existingWord, .judge)])
    #expect(
      f.coordinator.undoRecord?.operation == .restoredBuiltin(.deletedBuiltin(id: github.id)))

    await #expect(await f.coordinator.undoThroughClaim(pillID: pill.id) == .undone)
    #expect(f.library.redeletes == [github.id] && f.library.userWords.isEmpty)
    #expect(f.library.deletedBuiltins == [github], "tombstone back, alias gone")
  }

  @Test("already covered (the race between judge and save): nothing written, no pill, no telemetry")
  func alreadyCoveredRace() async {
    let f = fixture()
    f.library.userWords = [CustomWord(canonical: "Saira", aliases: ["sara"])]
    #expect(await f.coordinator.learn(original: "Sara", corrected: "saira", expectedTarget: .newWord) == .alreadyCovered)
    #expect(f.library.saves.isEmpty && f.presenter.calls.isEmpty && f.telemetry.events.isEmpty)
    #expect(f.coordinator.undoRecord == nil)
  }

  @Test(
    "the target that vanished between the read and the write is a refused save with the error pill, and nothing lands"
  )
  func targetGoneBetweenReads() async {
    let f = fixture()
    let saira = CustomWord(canonical: "Saira")
    f.library.userWords = [saira]
    // The word is deleted after the first read; the fake's `save` then
    // reports success but the reread finds no word with that id.
    f.library.beforeWrite = { f.library.userWords = [] }
    f.library.silentSave = true
    #expect(
      await f.coordinator.learn(original: "sara", corrected: "Saira", expectedTarget: .existingWord(saira.id))
        == .refused(.targetGone))
    #expect(f.telemetry.events == [.saveFailed(.targetGone)])
    #expect(
      f.presenter.calls == [
        .error(LearnedCorrectionSaveError(canonical: "Saira", reason: .targetGone))
      ])
    #expect(f.coordinator.undoRecord == nil)
  }

  @Test(
    "a word the judge saw as an existing target that is gone by the time the save resolves is refused as target_gone, never recreated"
  )
  func targetGoneBeforeResolution() async {
    let f = fixture()
    let saira = CustomWord(canonical: "Saira")
    // The filter saw Saira; the user deleted it while the judge was running.
    f.library.userWords = []
    await #expect(
      await f.coordinator.learn(original: "sara", corrected: "Saira", expectedTarget: .existingWord(saira.id))
        == .refused(.targetGone))
    #expect(f.library.saves.isEmpty && f.library.userWords.isEmpty, "nothing was written")
    #expect(f.telemetry.events == [.saveFailed(.targetGone)])
    #expect(f.coordinator.undoRecord == nil)
    // Control: the same spelling expected NEW is created.
    let g = fixture()
    g.library.userWords = []
    if case .learned = await g.coordinator.learn(original: "sara", corrected: "Saira", expectedTarget: .newWord) {
    } else {
      Issue.record("expected the new word to be learned")
    }
    #expect(g.library.userWords.map(\.canonical) == ["Saira"])
  }

  @Test(
    "a word deleted and re-created under the same spelling while the judge ran is a different word: refused as target_gone, the stranger untouched"
  )
  func replacedTargetIsNotWrittenTo() async {
    let f = fixture()
    let a = CustomWord(canonical: "Saira", category: .person)
    let b = CustomWord(canonical: "Saira", category: .brand)
    // The filter saw A; by the time the verdict lands, A is gone and B stands
    // in its place with the same canonical.
    f.library.userWords = [b]
    await #expect(
      await f.coordinator.learn(original: "sara", corrected: "Saira", expectedTarget: .existingWord(a.id))
        == .refused(.targetGone))
    #expect(f.library.saves.isEmpty && f.library.userWords == [b], "B was not written to")
    #expect(f.telemetry.events == [.saveFailed(.targetGone)])
    // Control: expected B itself is learned onto B.
    let g = fixture()
    g.library.userWords = [b]
    if case .learned = await g.coordinator.learn(original: "sara", corrected: "Saira", expectedTarget: .existingWord(b.id)) {
    } else {
      Issue.record("expected the existing word B to be updated")
    }
    #expect(g.library.userWords.first?.aliases == ["sara"])
  }

  @Test(
    "the original already belongs to another word as a trigger: refused as alias_owned_elsewhere, nothing written"
  )
  func originalOwnedElsewhere() async {
    let f = fixture()
    f.library.userWords = [
      CustomWord(canonical: "Sara", aliases: ["sarah"]),
      CustomWord(canonical: "Saira"),
    ]
    #expect(
      await f.coordinator.learn(original: "sarah", corrected: "Saira", expectedTarget: .newWord) == .refused(.aliasOwnedElsewhere))
    #expect(f.library.saves.isEmpty && f.telemetry.events == [.saveFailed(.aliasOwnedElsewhere)])
  }

  @Test(
    "the corrected phrase is another word's trigger: refused as alias_owned_elsewhere, nothing written"
  )
  func correctedOwnedElsewhere() async {
    let f = fixture()
    f.library.userWords = [CustomWord(canonical: "Tuist", aliases: ["twist"])]
    #expect(
      await f.coordinator.learn(original: "twizt", corrected: "twist", expectedTarget: .newWord) == .refused(.aliasOwnedElsewhere))
    #expect(f.library.saves.isEmpty)
  }

  @Test("a refused vocabulary write shows the error pill and offers no Undo")
  func saveRefusal() async {
    let f = fixture()
    f.library.saveRefusal = "disk full"
    #expect(
      await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
        == .refused(.vocabularyWriteFailed))
    #expect(f.telemetry.events == [.saveFailed(.vocabularyWriteFailed)])
    #expect(f.coordinator.undoRecord == nil && f.library.userWords.isEmpty)
  }

  @Test("a save that reports success but writes nothing is a failure: no pill, no learn_added")
  func silentNonWrite() async {
    let f = fixture()
    f.library.silentSave = true
    #expect(
      await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
        == .refused(.vocabularyWriteFailed))
    #expect(
      f.library.saves.count == 1 && f.telemetry.events == [.saveFailed(.vocabularyWriteFailed)])
    #expect(shown(f) == nil)
  }

  @Test("postSave is what the library holds after the write, not what was proposed")
  func postSaveComesFromTheReread() async throws {
    let f = fixture()
    f.library.userWords = [CustomWord(canonical: "Saira")]
    // The fake trims on persist; the coordinator proposes " sara " untrimmed.
    await f.coordinator.learn(original: " sara ", corrected: "Saira", expectedTarget: .newWord)
    let proposed = try #require(f.library.saves.first?.0)
    let record = try #require(f.coordinator.undoRecord)
    #expect(proposed.aliases == ["sara"], "the coordinator trims before proposing")
    #expect(record.postSave == f.library.userWords[0])
    #expect(record.postSave.learnedAliases == ["sara"])
  }

  @Test(
    "a second learn ends the first pill's Undo window: the first add stays, its record is gone, the overlay replaces the pill"
  )
  func newLearnInvalidatesThePreviousRecord() async throws {
    let f = fixture()
    await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    let first = try #require(shown(f))
    await f.coordinator.learn(original: "twist", corrected: "Tuist", expectedTarget: .newWord)
    let second = try #require(shown(f))
    #expect(f.coordinator.undoRecord?.pillID == second.id)
    #expect(f.presenter.calls == [.show(first), .show(second)], "two shows, no separate close")
    await #expect(await f.coordinator.undoThroughClaim(pillID: first.id) == .stale)
    #expect(f.library.userWords.map(\.canonical) == ["Kwmala", "Tuist"], "the first add stays")
  }

  // MARK: Presentation callbacks

  @Test("admission counts learn_undo_shown once; a repeat or a stale admission counts nothing")
  func admissionCountsOnce() async throws {
    let f = fixture()
    await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    let pill = try #require(shown(f))
    f.coordinator.pillAdmitted(pillID: pill.id)
    f.coordinator.pillAdmitted(pillID: pill.id)
    f.coordinator.pillAdmitted(pillID: UUID())
    #expect(f.telemetry.events == [.added(.newWord, .judge), .undoShown])
  }

  @Test(
    "expiry, decline or preemption removes the record; Undo afterwards is stale and writes nothing")
  func presentationEndRemovesTheRecord() async throws {
    let f = fixture()
    await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    let pill = try #require(shown(f))
    f.coordinator.pillEnded(pillID: UUID())
    #expect(f.coordinator.undoRecord != nil, "a stale end is a no-op")
    f.coordinator.pillEnded(pillID: pill.id)
    #expect(f.coordinator.undoRecord == nil)
    await #expect(await f.coordinator.undoThroughClaim(pillID: pill.id) == .stale)
    #expect(f.library.removes.isEmpty && f.library.userWords.count == 1)
    #expect(f.telemetry.events == [.added(.newWord, .judge)], "no undone row for a stale id")
  }

  // MARK: Undo exactness

  @Test(
    "Undo after the user changed the word (category, strictness or an alias) writes nothing and reports already_changed"
  )
  func changedLiveWordIsNotUndone() async throws {
    let f = fixture()
    f.library.userWords = [CustomWord(canonical: "Saira")]
    await f.coordinator.learn(original: "sara", corrected: "Saira", expectedTarget: .newWord)
    let pill = try #require(shown(f))
    f.library.userWords[0].category = .brand
    await #expect(await f.coordinator.undoThroughClaim(pillID: pill.id) == .alreadyChanged)
    #expect(f.library.updates.isEmpty && f.library.removes.isEmpty)
    #expect(f.library.userWords[0].aliases == ["sara"] && f.library.userWords[0].category == .brand)
    #expect(f.telemetry.events.last == .undone(.updated, .alreadyChanged, .judge, nil))
    #expect(f.presenter.calls.last == .close(pill.id))
    #expect(f.coordinator.undoRecord == nil)
  }

  @Test("Undo after the word was deleted by hand is already_changed")
  func deletedLiveWordIsNotUndone() async throws {
    let f = fixture()
    await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    let pill = try #require(shown(f))
    f.library.userWords = []
    await #expect(await f.coordinator.undoThroughClaim(pillID: pill.id) == .alreadyChanged)
    #expect(f.library.removes.isEmpty)
  }

  @Test(
    "an Undo write that is refused, or that reports success without landing, never shows Undone")
  func undoRefusalAndSilentNonWrite() async throws {
    let f = fixture()
    await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    let pill = try #require(shown(f))
    f.library.removeRefusal = "locked"
    await #expect(await f.coordinator.undoThroughClaim(pillID: pill.id) == .failed)
    #expect(f.telemetry.events.last == .undone(.added, .failed, .judge, nil))
    #expect(f.presenter.calls.last == .undoError(pill.id))
    #expect(f.library.userWords.count == 1, "the word stays")

    let g = fixture()
    g.library.userWords = [CustomWord(canonical: "Saira")]
    await g.coordinator.learn(original: "sara", corrected: "Saira", expectedTarget: .newWord)
    let pill2 = try #require(shown(g))
    g.library.silentUpdate = true
    await #expect(g.coordinator.undoThroughClaim(pillID: pill2.id) == .failed)
    #expect(!g.presenter.calls.contains(.undone(pill2.id)))
    #expect(g.telemetry.events.last == .undone(.updated, .failed, .judge, nil))
  }

  @Test("a stale Undo (unknown pill) closes that pill and touches nothing")
  func staleUndo() async {
    let f = fixture()
    let id = UUID()
    #expect(await f.coordinator.undoThroughClaim(pillID: id) == .stale)
    #expect(f.presenter.calls == [.close(id)] && f.telemetry.events.isEmpty)
  }

  @Test(
    "claimUndo takes the record at the click: a newer learn afterwards cannot replace it, and the claimed Undo still removes ITS word"
  )
  func claimedRecordSurvivesANewerLearn() async throws {
    let f = fixture()
    await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    let first = try #require(shown(f))
    let record = try #require(f.coordinator.claimUndo(pillID: first.id))
    #expect(record.pillID == first.id && f.coordinator.undoRecord == nil)

    await f.coordinator.learn(original: "twist", corrected: "Tuist", expectedTarget: .newWord)
    let second = try #require(shown(f))
    #expect(f.coordinator.undoRecord?.pillID == second.id, "the newer learn owns its own record")

    await #expect(
      await f.coordinator.performUndo(record: record, pillID: first.id) == .undone)
    #expect(f.library.userWords.map(\.canonical) == ["Tuist"], "only the claimed word went")
    #expect(f.coordinator.undoRecord?.pillID == second.id, "the write left the newer record alone")
    #expect(!f.presenter.calls.contains(.close(first.id)))
  }

  @Test("a second claim for the same pill finds nothing, closes only that pill and writes nothing")
  func repeatedClaimIsNil() async throws {
    let f = fixture()
    await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    let pill = try #require(shown(f))
    #expect(f.coordinator.claimUndo(pillID: pill.id) != nil)
    #expect(f.coordinator.claimUndo(pillID: pill.id) == nil)
    #expect(f.presenter.calls.last == .close(pill.id))
    #expect(f.library.removes.isEmpty && f.library.userWords.count == 1)
  }

  // MARK: Names from the screen (#5556)

  @Test(
    "#5556: a screen fix takes the first pair that is new, and none while an earlier Undo waits; a hand fix still replaces it"
  )
  func screenLearnKeepsTheEarlierUndo() async throws {
    let f = fixture()
    f.library.userWords = [
      CustomWord(canonical: "Saira", aliases: ["sarra"]),
      CustomWord(canonical: "Tuist", aliases: ["twist"]),
    ]
    let zek = ScreenPair(heard: "Zorvick", shown: "Zorvik")
    // Already covered, owned by another word, then a new one, and only the first new one.
    await f.coordinator.learnScreenNames([
      ScreenPair(heard: "sarra", shown: "Saira"), ScreenPair(heard: "twist", shown: "Twyst"),
      ScreenPair(heard: "Kerov", shown: "Kairav"), zek,
    ]) { true }
    #expect(f.library.userWords.map(\.canonical) == ["Saira", "Tuist", "Kairav"])
    #expect(f.telemetry.events.contains(.added(.newWord, .screen)))
    let first = try #require(shown(f))

    await #expect(await f.coordinator.learnScreenNames([zek]) { true } == .noLongerWanted)
    #expect(f.coordinator.undoRecord?.pillID == first.id && f.library.userWords.count == 3)

    await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    #expect(f.coordinator.undoRecord?.pillID != first.id && f.library.userWords.count == 4)
  }

  @Test("#5556: one Undo of a screen pair blocks it, and it is not saved again")
  func oneUndoBlocksAScreenPair() async throws {
    let f = fixture()
    let pair = ScreenPair(heard: "Kerov", shown: "Kairav")
    await f.coordinator.learnScreenNames([pair]) { true }
    let pill = try #require(shown(f))
    await #expect(await f.coordinator.undoThroughClaim(pillID: pill.id) == .undone)
    #expect(f.memory.isBlocked(CorrectionPairKey.make(original: "Kerov", corrected: "Kairav")))
    await f.coordinator.learnScreenNames([pair]) { true }
    #expect(f.library.userWords.isEmpty)
  }

  @Test("#5791: replacing pair 1 of 2 before save lock executes saves only surviving pair 2")
  func survivingPairsEvaluatedInsideWriteLock() async throws {
    let f = fixture()
    var surviving = [
      ScreenPair(heard: "Kerov", shown: "Kairav"),
      ScreenPair(heard: "Zorvick", shown: "Zorvik"),
    ]
    var gate: CheckedContinuation<Void, Never>?
    var entered = false
    f.library.holdNextAction = {
      await withCheckedContinuation { continuation in
        entered = true
        gate = continuation
      }
    }
    let saveTask = Task {
      await f.coordinator.learnScreenNames({ surviving }, stillWanted: { true })
    }
    while entered == false { await Task.yield() }
    surviving.removeFirst()
    gate?.resume()
    let outcome = await saveTask.value
    #expect(f.library.userWords.map(\.canonical) == ["Zorvik"])
    #expect(shown(f)?.canonical == "Zorvik")
    if case .learned = outcome {
    } else {
      Issue.record("expected surviving second pair to save")
    }
  }

  // MARK: Learning memory (#3975)

  @Test(
    "a pair the user blocked is refused before any write: no word, no pill, no learn_save_failed, outcome blocked"
  )
  func blockedPairIsNeverSaved() async throws {
    let f = fixture()
    for _ in 0..<2 {
      await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
      let pill = try #require(shown(f))
      await #expect(await f.coordinator.undoThroughClaim(pillID: pill.id) == .undone)
    }
    let key = CorrectionPairKey.make(original: "kumala", corrected: "Kwmala")
    #expect(f.memory.isBlocked(key))
    let callsBefore = f.presenter.calls.count
    let eventsBefore = f.telemetry.events
    await #expect(
      await f.coordinator.learn(original: " KUMALA ", corrected: "kwmala", expectedTarget: .newWord)
        == .blocked, "any letter case and surrounding space is the same pair")
    #expect(f.library.userWords.isEmpty && f.presenter.calls.count == callsBefore)
    #expect(f.telemetry.events == eventsBefore)
    // The reverse pair is its own pair.
    await #expect(await f.coordinator.learn(original: "Kwmala", corrected: "kumala", expectedTarget: .newWord) != .blocked)
  }

  @Test(
    "the first proven Undo watches the pair, the second blocks it; each reports learn_undone memory and one learn_refused_by_user"
  )
  func undoRecordsOneNo() async throws {
    let f = fixture()
    let key = CorrectionPairKey.make(original: "kumala", corrected: "Kwmala")
    await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    let first = try #require(shown(f))
    await #expect(await f.coordinator.undoThroughClaim(pillID: first.id) == .undone)
    #expect(f.memory.entry(key)?.userNos == 1 && f.memory.isBlocked(key) == false)
    #expect(
      f.telemetry.events.suffix(2) == [
        .undone(.added, .undone, .judge, .watching), .refusedByUser(.undo, .watching),
      ])
    // One Undo alone never blocks: the same fix is learned again.
    await #expect(
      await f.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
        != .blocked)
    let second = try #require(shown(f))
    await #expect(await f.coordinator.undoThroughClaim(pillID: second.id) == .undone)
    #expect(f.memory.isBlocked(key))
    // #5006: the Blocked words list shows the pair as written, not casefolded.
    #expect(f.memory.blockedPairs.map { [$0.heard, $0.fixed] } == [["kumala", "Kwmala"]])
    #expect(
      f.telemetry.events.suffix(2) == [
        .undone(.added, .undone, .judge, .blocked), .refusedByUser(.undo, .blocked),
      ])
  }

  @Test(
    "a repeat learn carries via=repeat into learn_added, the Undo record and learn_undone")
  func repeatProvenance() async throws {
    let f = fixture()
    await f.coordinator.learn(
      original: "kumala", corrected: "Kwmala", expectedTarget: .newWord, via: .repeat)
    let pill = try #require(shown(f))
    #expect(f.telemetry.events == [.added(.newWord, .repeat)])
    #expect(f.coordinator.undoRecord?.via == .repeat)
    #expect(
      f.coordinator.undoRecord?.pairKey
        == CorrectionPairKey.make(original: "kumala", corrected: "Kwmala"))
    await f.coordinator.undoThroughClaim(pillID: pill.id)
    #expect(
      f.telemetry.events.suffix(2) == [
        .undone(.added, .undone, .repeat, .watching), .refusedByUser(.undo, .watching),
      ])
  }

  @Test(
    "an Undo that finds the word changed, fails to land, or names a stale pill records no no and sends no refusal row"
  )
  func onlyAProvenUndoIsANo() async throws {
    let key = CorrectionPairKey.make(original: "kumala", corrected: "Kwmala")
    let changed = fixture()
    await changed.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    let pill1 = try #require(shown(changed))
    changed.library.userWords[0].category = .brand
    await #expect(changed.coordinator.undoThroughClaim(pillID: pill1.id) == .alreadyChanged)
    #expect(changed.memory.entry(key) == nil)
    #expect(changed.telemetry.events.last == .undone(.added, .alreadyChanged, .judge, nil))

    let failed = fixture()
    await failed.coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    let pill2 = try #require(shown(failed))
    failed.library.removeRefusal = "locked"
    await #expect(failed.coordinator.undoThroughClaim(pillID: pill2.id) == .failed)
    #expect(failed.memory.entry(key) == nil)
    #expect(failed.telemetry.events.last == .undone(.added, .failed, .judge, nil))

    let stale = fixture()
    await #expect(stale.coordinator.undoThroughClaim(pillID: UUID()) == .stale)
    #expect(stale.memory.entry(key) == nil && stale.telemetry.events.isEmpty)
  }

  @Test(
    "a proven Undo whose memory write cannot land still undoes; learn_undone omits memory and no refusal row is sent"
  )
  func undoWithMemoryNotRemembered() async throws {
    let library = LearnedLibraryFake()
    let telemetry = LearnedTelemetrySpy()
    let presenter = LearnedPresenterSpy()
    let dir = TestTemporaryDirectory.url
      .appendingPathComponent("ew-learn-memory-\(UUID().uuidString)", isDirectory: true)
    let memory = LearnMemory(
      fileURL: dir.appendingPathComponent(LearnMemory.fileName),
      lockSyscall: { _, _ in
        errno = EIO
        return -1
      })
    let coordinator = LearnedCorrectionCoordinator(
      vocabulary: library.access, memory: memory, telemetry: telemetry)
    coordinator.attach(presenter: presenter)
    await coordinator.learn(original: "kumala", corrected: "Kwmala", expectedTarget: .newWord)
    let pill = try #require(presenter.offers.last)
    await #expect(await coordinator.undoThroughClaim(pillID: pill.id) == .undone)
    #expect(library.userWords.isEmpty, "the Undo itself landed")
    #expect(telemetry.events.last == .undone(.added, .undone, .judge, nil))
    #expect(!telemetry.events.contains { if case .refusedByUser = $0 { true } else { false } })
  }

  // MARK: Privacy

  @Test("telemetry carries enums only: no canonical, no alias, no id")
  func telemetryIsEnumsOnly() async throws {
    let f = fixture()
    f.library.userWords = [CustomWord(canonical: "Saira")]
    await f.coordinator.learn(original: "sara", corrected: "Saira", expectedTarget: .newWord)
    let pill = try #require(shown(f))
    f.coordinator.pillAdmitted(pillID: pill.id)
    await f.coordinator.undoThroughClaim(pillID: pill.id)
    #expect(
      f.telemetry.events == [
        .added(.existingWord, .judge), .undoShown, .undone(.updated, .undone, .judge, .watching),
        .refusedByUser(.undo, .watching),
      ])
    // The spy's event type has no String or UUID payload, which is the point:
    // there is no place a word could ride.
    for event in f.telemetry.events {
      #expect(
        !String(describing: event).contains("Saira") && !String(describing: event).contains("sara"))
    }
  }
}
