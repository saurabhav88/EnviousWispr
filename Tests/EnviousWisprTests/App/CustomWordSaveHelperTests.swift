import EnviousWisprCore
import EnviousWisprPostProcessing
import Foundation
import Testing

@testable import EnviousWisprAppKit
import EnviousWisprAppKitTestSupport

/// #996 §4: the shared save helper lifted from Quick Add. The Quick Add
/// entrypoint and the write-then-confirm keep their exact pre-lift behaviour
/// (the Quick Add suites are the regression oracle); `proposalTarget` is the
/// corrected-string entrypoint the proposal coordinator will use.
@MainActor
@Suite("CustomWordSaveHelper (#996)", .tags(.driftGuard))
struct CustomWordSaveHelperTests {
  typealias H = CustomWordSaveHelper

  private static func candidate(_ word: CustomWord) -> QuickAddRanker.Candidate {
    QuickAddRanker.Candidate(word: word, score: 1, alreadyHasHeardSpelling: false)
  }

  private static func isolatedCoordinator() -> CustomWordsCoordinator {
    let dir = TestTemporaryDirectory.url
      .appendingPathComponent("ew-save-helper-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return CustomWordsCoordinator(
      manager: CustomWordsManager(fileURL: dir.appendingPathComponent("custom-words.json")))
  }

  // MARK: quickAddTarget (Quick Add's resolver, unchanged)

  @Test(
    "a live user candidate resolves to the CURRENT entry, edits made while the panel sat open included"
  )
  func liveCandidateCarriesCurrentEntry() {
    let snapshot = CustomWord(canonical: "Codex", aliases: ["codecs"])
    let edited = CustomWord(
      id: snapshot.id, canonical: "Codex CLI", aliases: ["codecs", "kodex"], category: .brand)
    #expect(H.quickAddTarget(for: Self.candidate(snapshot), in: [edited], packTerms: { [] }) == .live(edited))
  }

  @Test("a deleted user candidate is gone, even when another word now reuses its canonical")
  func deletedCandidateStaysRefused() {
    let deleted = CustomWord(canonical: "Codex")
    let impostor = CustomWord(canonical: "Codex")
    #expect(H.quickAddTarget(for: Self.candidate(deleted), in: [impostor], packTerms: { [] }) == .gone)
    #expect(H.quickAddTarget(for: Self.candidate(deleted), in: [], packTerms: { [] }) == .gone)
  }

  @Test(
    "a pack candidate resolves live by id first, then by canonical, then converts to an override")
  func packCandidateOrder() {
    let pack = CustomWord(canonical: "Kubernetes", source: .pack)
    // Overridden while open: same id now lives in the user library.
    let overridden = CustomWord(
      id: pack.id, canonical: "Kubernetes", aliases: ["cube"], source: .user)
    #expect(H.quickAddTarget(for: Self.candidate(pack), in: [overridden], packTerms: { [pack] }) == .live(overridden))
    // Same canonical under a DIFFERENT id: merge into the user's own entry.
    let sameName = CustomWord(canonical: "kubernetes", aliases: ["k8s"])
    #expect(H.quickAddTarget(for: Self.candidate(pack), in: [sameName], packTerms: { [pack] }) == .live(sameName))
    // Nothing in the user library: a user-owned override keeping the pack's id.
    guard case .override(let converted) = H.quickAddTarget(for: Self.candidate(pack), in: [], packTerms: { [pack] }) else {
      Issue.record("expected override")
      return
    }
    #expect(
      converted.id == pack.id && converted.source == .user && converted.canonical == "Kubernetes")
  }

  // MARK: proposalTarget (the corrected-string entrypoint)

  @Test(
    "proposalTarget: user canonical first, then enabled pack term as an override, else new; no id minted"
  )
  func proposalTargetOrder() {
    let user = CustomWord(canonical: "Saira", aliases: ["sarah"])
    let pack = CustomWord(canonical: "saira", source: .pack)
    #expect(H.proposalTarget(for: "saira", in: [user], packTerms: [pack]) == .existing(user))
    #expect(H.proposalTarget(for: " Saira ", in: [user], packTerms: []) == .existing(user))
    guard
      case .packOverride(let converted) = H.proposalTarget(for: "SAIRA", in: [], packTerms: [pack])
    else {
      Issue.record("expected packOverride")
      return
    }
    #expect(converted.id == pack.id && converted.source == .user)
    #expect(H.proposalTarget(for: "Sairah", in: [user], packTerms: [pack]) == .new)
    #expect(H.proposalTarget(for: "", in: [user], packTerms: [pack]) == .new)
  }

  @Test("proposalTarget matches the filter's normalisation: NFC and casefold, never aliases")
  func proposalTargetNormalisation() {
    let user = CustomWord(canonical: "Müller", aliases: ["mueller"])
    // Decomposed spelling of the same name.
    #expect(H.proposalTarget(for: "Mu\u{0308}ller", in: [user], packTerms: []) == .existing(user))
    // An alias is not a canonical: the corrected spelling must be the word itself.
    #expect(H.proposalTarget(for: "mueller", in: [user], packTerms: []) == .new)
  }

  // MARK: saveConfirmingSpelling (write, then prove the spelling landed, one command)
  //
  // A fresh manager seeds the built-in defaults, so counts are read against
  // that baseline and words are found by id, never by position.

  private static func word(_ id: UUID, in coordinator: CustomWordsCoordinator) -> CustomWord? {
    coordinator.customWords.first { $0.id == id }
  }

  @Test("a new word is added, an existing one updated, and nil is returned only when the spelling is on the word")
  func saveRoutesAndConfirms() async {
    let coordinator = Self.isolatedCoordinator()
    let baseline = coordinator.customWords.count
    let word = CustomWord(canonical: "Saira", aliases: ["sarah"])
    #expect(
      await coordinator.saveConfirmingSpelling(word, carrying: " sarah ", kind: .hardSwap)
        == .saved(confirmedKind: .hardSwap))
    #expect(coordinator.customWords.count == baseline + 1)
    #expect(Self.word(word.id, in: coordinator)?.aliases == ["sarah"])

    var updated = word
    updated.aliases.append("sara")
    #expect(
      await coordinator.saveConfirmingSpelling(updated, carrying: "sara", kind: .hardSwap)
        == .saved(confirmedKind: .hardSwap))
    #expect(coordinator.customWords.count == baseline + 1, "update, not a second add")
    #expect(Self.word(word.id, in: coordinator)?.aliases == ["sarah", "sara"])
  }

  @Test("a refusal from the coordinator is propagated as its message")
  func refusalPropagates() async {
    let coordinator = Self.isolatedCoordinator()
    let baseline = coordinator.customWords.count
    let tooLong = CustomWord(canonical: String(repeating: "x", count: 600))
    let result = await coordinator.saveConfirmingSpelling(tooLong, carrying: "x", kind: .hardSwap)
    guard case .refused = result else {
      Issue.record("expected a refusal, got \(result)")
      return
    }
    #expect(coordinator.customWords.count == baseline && Self.word(tooLong.id, in: coordinator) == nil)
  }

  @Test("a silent non-write is caught by the landed check: the spelling is not on the word, so the save is reported as not saved")
  func silentNonWriteIsReported() async {
    let coordinator = Self.isolatedCoordinator()
    let existing = CustomWord(canonical: "Codex")
    #expect(await coordinator.add(existing) == nil)
    let baseline = coordinator.customWords.count
    // Same canonical under a new id: `add` refuses silently (returns nil) and
    // writes nothing, so the spelling never lands and the helper says so.
    let twin = CustomWord(canonical: "Codex", aliases: ["kodex"])
    let result = await coordinator.saveConfirmingSpelling(twin, carrying: "kodex", kind: .hardSwap)
    #expect(result == .refused(QuickAddPanelCopy.newWordNotSaved))
    #expect(coordinator.customWords.count == baseline)
    #expect(Self.word(existing.id, in: coordinator)?.aliases == [])
    #expect(Self.word(twin.id, in: coordinator) == nil)
  }

  @Test("#5075: each kind is stored and confirmed from the write itself; a spelling already stored keeps its kind")
  func kindIsStoredAndConfirmed() async {
    let coordinator = Self.isolatedCoordinator()
    var word = CustomWord(canonical: "Zorblax", aliases: ["zor blax"])
    #expect(await coordinator.add(word) == nil)
    word.aliases.append("sorb lax")
    #expect(
      await coordinator.saveConfirmingSpelling(word, carrying: "sorb lax", kind: .selfLearning)
        == .saved(confirmedKind: .selfLearning))
    word.aliases.append("zor black")
    #expect(
      await coordinator.saveConfirmingSpelling(word, carrying: "zor black", kind: .hardSwap)
        == .saved(confirmedKind: .hardSwap))
    #expect(
      await coordinator.saveConfirmingSpelling(word, carrying: "Zor Blax", kind: .selfLearning)
        == .alreadyHad)
    #expect(Self.word(word.id, in: coordinator)?.learnedAliases == ["sorb lax"])
  }

  @Test("Accepting a pack term does not restore a deleted built-in with the same name")
  func acceptingPackTermKeepsBuiltInDeleted() async throws {
    let coordinator = Self.isolatedCoordinator()
    let builtin = try #require(coordinator.customWords.first { $0.canonical == "CLI" })
    _ = await coordinator.remove(id: builtin.id)
    let packOverride = CustomWord(canonical: "CLI", aliases: ["see ell eye"])

    #expect(
      await coordinator.saveConfirmingSpelling(packOverride, carrying: "see ell eye", kind: .hardSwap)
        == .refused(QuickAddPanelCopy.newWordNotSaved))
    #expect(await coordinator.refreshFromDiskIfPossible())
    #expect(coordinator.customWords.contains { $0.canonical == "CLI" } == false)
  }

  @Test("#5075: compose reports a creation only from its own receipt; a deleted built-in stays deleted")
  func composeCreationComesFromTheReceipt() async throws {
    let coordinator = Self.isolatedCoordinator()
    let new = CustomWord(canonical: "Saira", aliases: ["sarah"], learnedAliases: ["sarah"])
    let created = await coordinator.addReportingCreation(new)
    #expect(QuickAddWiring.newWordResult(created, draft: new) == .created(canonical: "Saira", saveKind: .selfLearning))
    let builtin = try #require(coordinator.customWords.first { $0.source == .builtin && !$0.aliases.isEmpty })
    _ = await coordinator.remove(id: builtin.id)
    let again = CustomWord(canonical: builtin.canonical, aliases: [builtin.aliases[0]])
    let result = await coordinator.addReportingCreation(again)
    #expect(QuickAddWiring.newWordResult(result, draft: again).isRefused)
    #expect(Self.word(builtin.id, in: coordinator) == nil)
    #expect(await coordinator.refreshFromDiskIfPossible())
    #expect(Self.word(builtin.id, in: coordinator) == nil)
  }
}
