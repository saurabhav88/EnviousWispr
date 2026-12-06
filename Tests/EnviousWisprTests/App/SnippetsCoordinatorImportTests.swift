import AppKit
import EnviousWisprCore
import Foundation
import SwiftUI
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprPostProcessing
import EnviousWisprAppKitTestSupport
import EnviousWisprServices

/// Awaitable forms of the ordered commands, for fixtures and assertions.
extension SnippetsCoordinator {
  @discardableResult func save(_ snippet: Snippet) async -> Bool {
    await admitSave(snippet).result() == .saved
  }
  @discardableResult func delete(_ snippet: Snippet) async -> Bool {
    await admitDelete(snippet).result() == .saved
  }
  /// Startup is the first queued command, so a refresh answers after it.
  func started() async { _ = await admitRefresh().result() }
}

/// A controlled readiness deadline (#4930 phase 6): a wait's budget ends when `fire()` is
/// called, never by elapsed time, and a cancelled wait returns. `reached` signals that a wait
/// has started its timer.
final class ManualDeadline: @unchecked Sendable {
  let reached = BoundedWait.Signal()
  private let lock = NSLock()
  private var fired = false
  private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
  /// The gate's clock never advances: only `fire()` ends a wait, so a slow runner cannot turn
  /// a ready startup into an expired one.
  private let instant = ContinuousClock.now

  func wait() async {
    reached.fire()
    let id = UUID()
    await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        let ended = lock.withLock { () -> Bool in
          if fired { return true }
          waiters[id] = continuation
          return false
        }
        if ended { continuation.resume() } else if Task.isCancelled { release(id) }
      }
    } onCancel: {
      release(id)
    }
  }

  private func release(_ id: UUID) {
    lock.withLock { waiters.removeValue(forKey: id) }?.resume()
  }

  func fire() {
    let ready = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
      fired = true
      defer { waiters = [:] }
      return Array(waiters.values)
    }
    for waiter in ready { waiter.resume() }
  }

  /// A gate whose waits end only through this deadline or `markReady()`.
  @MainActor func gate() -> SnippetStartupGate {
    let instant = instant
    return SnippetStartupGate(now: { instant }, deadline: { _ in await self.wait() })
  }
}

/// Holds the snippet worker inside its lock seam while armed, and records whether any lock
/// was ever taken on the main thread: the oracle for "Settings reads no disk".
final class SnippetWorkerHold: @unchecked Sendable {
  let hold = WorkerHold()
  private let state = OSAllocatedUnfairLock(initialState: (armed: false, mainCalls: 0))
  var mainThreadLockCalls: Int { state.withLock { $0.mainCalls } }
  func arm() { state.withLock { $0.armed = true } }
  func observe() {
    let (armed, _) = state.withLock { s -> (Bool, Void) in
      if Thread.isMainThread { s.mainCalls += 1 }
      return (s.armed, ())
    }
    if armed && !Thread.isMainThread { hold.park() }
  }
  func manager(at url: URL) -> SnippetsManager {
    SnippetsManager(fileURL: url, lockObserver: { _, _, _ in self.observe() })
  }
}

/// #2997 — what the coordinator publishes after an import, and how it reports the store.
/// #4930 phase 6: the one ordered path: admission at the click, publication before receipts,
/// startup readiness, and Settings that never reads the disk.
///
/// `.productOutcome`: when this fails the settings list and the dictation drivers disagree
/// about which snippets exist, an edit made during an import is silently undone, every
/// snippet is switched off for the session, or a stale review is shown as a failure.
@MainActor
@Suite("Snippets coordinator import (#2997)", .tags(.productOutcome, .localParallel))
struct SnippetsCoordinatorImportTests {

  private static func url() -> URL {
    TestTemporaryDirectory.url
      .appendingPathComponent("ew-snippets-coordinator-\(UUID().uuidString)", isDirectory: true)
      .appendingPathComponent("snippets.json")
  }

  private func makeCoordinator() async -> (SnippetsCoordinator, SnippetsManager) {
    let manager = SnippetsManager(fileURL: Self.url())
    // A first launch seeds starter snippets; the tests want a known list, so clear them.
    let coordinator = SnippetsCoordinator(manager: manager)
    await coordinator.started()
    for starter in coordinator.snippets { await coordinator.delete(starter) }
    return (coordinator, manager)
  }

  /// A complete file from a NEWER app: the store reads it as unreadable (unknown data that
  /// must not be overwritten), which is the case these tests stage. A truncated document
  /// would instead be archived as corrupt and read as empty.
  private static let newerVersionFile = Data(
    "{\"version\": 99, \"keyword\": \"backslash\", \"snippets\": []}".utf8)

  private func plan(
    _ coordinator: SnippetsCoordinator, additions: [Snippet]
  ) -> SnippetsCoordinator.SnippetImportCommitPlan {
    SnippetsCoordinator.SnippetImportCommitPlan(
      baseline: coordinator.snippets, additions: additions)
  }

  /// The Snippets page rendered by the real view against `coordinator`.
  private func render(_ coordinator: SnippetsCoordinator) {
    _ = NSApplication.shared
    let host = NSHostingView(
      rootView: SnippetsView().environment(coordinator)
        .environment(SettingsManager(defaults: TestDefaults.suite("ew.snippetsHost.\(UUID().uuidString)")!)))
    host.frame = NSRect(x: 0, y: 0, width: 820, height: 900)
    let window = NSWindow(
      contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    if let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
      host.cacheDisplay(in: host.bounds, to: rep)
    }
    window.contentView = nil
  }

  @Test("Settings renders without a disk read while startup and then a save are held; startup publishes before readiness")
  func settingsRendersWhileStartupAndSaveAreHeld() async throws {
    let held = SnippetWorkerHold()
    held.arm()
    let coordinator = SnippetsCoordinator(
      manager: held.manager(at: Self.url()), startup: ManualDeadline().gate())
    try await BoundedWait.until(held.hold.reached)
    var order: [String] = []
    coordinator.onVocabularyChanged = { _ in order.append("published") }
    let ready = Task { @MainActor in
      let outcome = await coordinator.startup.wait()
      order.append("ready")
      return outcome
    }

    render(coordinator)
    #expect(coordinator.startup.isReady == false && coordinator.snippets.isEmpty)
    held.hold.open()
    #expect(await ready.value == .ready)
    #expect(order == ["published", "ready"])
    #expect(coordinator.snippets.count == SnippetStarters.all.count)

    // A save held on the worker: the page renders from the published list.
    let heldAgain = SnippetWorkerHold()
    let second = SnippetsCoordinator(manager: heldAgain.manager(at: Self.url()))
    await second.started()
    heldAgain.arm()
    let saving = second.admitSave(Snippet(trigger: "late", expansion: "x"))
    try await BoundedWait.until(heldAgain.hold.reached)
    render(second)
    heldAgain.hold.open()
    #expect(await saving.result() == .saved)
    #expect(held.mainThreadLockCalls == 0 && heldAgain.mainThreadLockCalls == 0, "no disk read on main")
  }

  @Test("A terminal startup failure still publishes the empty list with the default keyword, and readiness")
  func terminalStartupFailuresKeepTheDefaultKeyword() async throws {
    // An unreadable file: the banner, an empty list, the default keyword.
    let url = Self.url()
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Self.newerVersionFile.write(to: url)
    let unreadable = SnippetsCoordinator(manager: SnippetsManager(fileURL: url))
    await unreadable.started()
    #expect(unreadable.storeUnreadable && unreadable.snippets.isEmpty && unreadable.startup.isReady)
    #expect(unreadable.keyword == SnippetVocabulary.defaultKeyword)

    // A store whose folder cannot exist (its parent is a file): the lock cannot be taken.
    let blocker = TestTemporaryDirectory.url.appendingPathComponent("blocker-\(UUID().uuidString)")
    try Data([0]).write(to: blocker)
    let indeterminate = SnippetsCoordinator(
      manager: SnippetsManager(fileURL: blocker.appendingPathComponent("snippets.json")))
    await indeterminate.started()
    #expect(indeterminate.storeUnreadable == false && indeterminate.startup.isReady)
    #expect(indeterminate.keyword == SnippetVocabulary.defaultKeyword)
  }

  @Test("The published list follows the disk when another copy replaces the file after the local write")
  func publicationIsVerifiedAgainstTheDisk() async throws {
    let (coordinator, manager) = await makeCoordinator()
    let other = SnippetsManager(fileURL: manager.storageURL)
    let theirs = Snippet(trigger: "theirs", expansion: "y")
    manager.afterTransactionForTesting = {
      _ = try? other.upsert(theirs)
      manager.afterTransactionForTesting = nil
    }
    #expect(await coordinator.admitSave(Snippet(trigger: "mine", expansion: "x")).result() == .saved)
    #expect(Set(coordinator.snippets.map(\.trigger)) == ["mine", "theirs"])

    let more = Snippet(trigger: "imported", expansion: "z")
    let again = Snippet(trigger: "theirs again", expansion: "w")
    manager.afterTransactionForTesting = {
      _ = try? other.upsert(again)
      manager.afterTransactionForTesting = nil
    }
    let outcome = await coordinator.admitImport(plan(coordinator, additions: [more])).result()
    guard case .committed(let receipt) = outcome else {
      Issue.record("not committed: \(outcome)")
      return
    }
    #expect(receipt.addedIDs == [more.id], "the receipt keeps the local outcome")
    #expect(Set(coordinator.snippets.map(\.trigger)) == ["mine", "theirs", "imported", "theirs again"])
  }

  @Test("Startup and a refresh publish what verification found when another copy replaces the file after the read")
  func startupAndRefreshAreVerified() async throws {
    let url = Self.url()
    let manager = SnippetsManager(fileURL: url)
    let other = SnippetsManager(fileURL: url)
    let early = Snippet(trigger: "after startup read", expansion: "a")
    manager.afterTransactionForTesting = {
      _ = try? other.upsert(early)
      manager.afterTransactionForTesting = nil
    }
    let coordinator = SnippetsCoordinator(manager: manager, startup: ManualDeadline().gate())
    // Readiness itself (not a later refresh) must come with the verified list.
    #expect(await coordinator.startup.wait() == .ready)
    #expect(coordinator.snippets.map(\.trigger).contains("after startup read"), "readiness waited for the verified list")

    let late = Snippet(trigger: "after refresh read", expansion: "b")
    manager.afterTransactionForTesting = {
      _ = try? other.upsert(late)
      manager.afterTransactionForTesting = nil
    }
    let handedToReview = await coordinator.admitRefresh().result()
    #expect(handedToReview.snippets.map(\.trigger).contains("after refresh read"))
  }

  @Test("A save completes while another copy holds the lock after the commit; the last verified list stays, marked stale, until a refresh")
  func saveDoesNotWaitForALockTakenAfterTheCommit() async throws {
    let (coordinator, manager) = await makeCoordinator()
    let lockPath = manager.storageURL.appendingPathExtension("lock").path
    let fd = Foundation.open(lockPath, O_RDWR | O_CREAT, 0o600)
    try #require(fd >= 0)
    manager.afterTransactionForTesting = {
      flock(fd, LOCK_EX)
      manager.afterTransactionForTesting = nil
    }
    let saving = Task { await coordinator.admitSave(Snippet(trigger: "mine", expansion: "x")).result() }
    let outcome = try await BoundedWait.result(
      of: saving, deadline: .seconds(5), onExpiry: { flock(fd, LOCK_UN) }
    ).get()
    flock(fd, LOCK_UN)
    close(fd)
    #expect(outcome == .saved, "the receipt reports the local write")
    #expect(!coordinator.snippets.map(\.trigger).contains("mine"), "not published as current")
    #expect(coordinator.isPublicationStale)
    #expect(await coordinator.admitRefresh().result().snippets.map(\.trigger).contains("mine"))
    #expect(coordinator.isPublicationStale == false, "the refresh reconciled it")
  }

  @Test("A published keyword never overwrites the field while a submission is pending")
  func publicationDoesNotOverwriteAPendingKeywordDraft() {
    typealias View = SnippetsView
    #expect(View.fieldUpdate(published: "old", focused: false, submissionPending: true, edited: false) == nil)
    #expect(View.fieldUpdate(published: "old", focused: true, submissionPending: false, edited: true) == nil)
    #expect(View.fieldUpdate(published: "old", focused: false, submissionPending: false, edited: true) == "old")
  }

  /// The keyword field's decision table (published K, newest pending P, will-be-saved V = P ?? K):
  /// blur submits iff the field is dirty (typed in) and field != V; a published value fills the field unless a submission is
  /// pending or it is focused and edited; the newest receipt shows K only if the field is still
  /// what was submitted.
  @Test("Keyword field decisions: blur, publication and receipt, including reverting a pending edit")
  func keywordFieldDecisionTable() {
    typealias V = SnippetsView
    // Blur (field, will-be-saved, dirty): submits iff the person typed AND field != V.
    #expect(V.submitsOnFocusLoss(field: "k", willBeSaved: "k", dirty: false) == false)
    #expect(V.submitsOnFocusLoss(field: "x", willBeSaved: "k", dirty: true))
    #expect(V.submitsOnFocusLoss(field: "alpha", willBeSaved: "alpha", dirty: true) == false)
    #expect(V.submitsOnFocusLoss(field: "k", willBeSaved: "alpha", dirty: true), "the revert case submits")
    #expect(V.submitsOnFocusLoss(field: "x", willBeSaved: "alpha", dirty: true))
    #expect(
      V.submitsOnFocusLoss(field: "", willBeSaved: "custom", dirty: false) == false,
      "untouched and not caught up to the published custom keyword: nothing is submitted")
    // Publication (focused, pending, edited): everything except pending and focused-edited fills.
    for (focused, pending, edited, fills) in [
      (false, false, false, true), (false, false, true, true), (true, false, false, true),
      (true, false, true, false), (false, true, false, false), (true, true, true, false),
    ] {
      let shown = V.fieldUpdate(
        published: "p", focused: focused, submissionPending: pending, edited: edited)
      #expect((shown == "p") == fills, "focused \(focused) pending \(pending) edited \(edited)")
    }
    // Receipt (field, newest): only the newest receipt over an unchanged field shows the saved value.
    #expect(V.fieldAfterReceipt(field: "a", submitted: "a", isNewest: true, published: "p") == "p")
    #expect(V.fieldAfterReceipt(field: "k", submitted: "a", isNewest: true, published: "p") == nil)
    #expect(V.fieldAfterReceipt(field: "a", submitted: "a", isNewest: false, published: "p") == nil)
  }

  @Test("Import Review compares only against a verified list; unreadable fails with the existing sentence")
  func reviewNeedsAVerifiedList() throws {
    let list = SnippetVocabulary(snippets: [Snippet(trigger: "a", expansion: "b")], keyword: "k", generation: 1)
    #expect(try SnippetsCoordinator.RefreshResult.verified(list).snippetsForReview().count == 1)
    #expect(throws: SnippetsCoordinator.RefreshNotVerified.self) {
      try SnippetsCoordinator.RefreshResult.notVerified(list).snippetsForReview()
    }
    do {
      _ = try SnippetsCoordinator.RefreshResult.unreadable(list).snippetsForReview()
      Issue.record("an unreadable store produced a review list")
    } catch {
      #expect(error.localizedDescription == SnippetsCoordinator.message(for: SnippetStoreError.existingFileUnreadable))
    }
  }

  @Test("The last keyword submission wins over a pending one; a refused one reports")
  func lastKeywordSubmissionWins() async throws {
    let held = SnippetWorkerHold()
    let manager = held.manager(at: Self.url())
    let coordinator = SnippetsCoordinator(manager: manager)
    await coordinator.started()
    held.arm()
    let first = try #require(coordinator.submitKeyword("alpha"))
    try await BoundedWait.until(held.hold.reached)
    // Equal to the PUBLISHED keyword, but not to the pending one: still a submission.
    let second = try #require(coordinator.submitKeyword(SnippetVocabulary.defaultKeyword))
    held.hold.open()
    _ = await first.result()
    _ = await second.result()
    #expect(coordinator.keyword == SnippetVocabulary.defaultKeyword)
    #expect(manager.load().keyword == SnippetVocabulary.defaultKeyword)

    coordinator.closeAdmission()
    let refused = try #require(coordinator.submitKeyword("beta"))
    #expect(await refused.result() != .saved)
    #expect(coordinator.errorMessage != nil, "a Quit-refused keyword is not silently dropped")
  }

  @Test("Startup work runs after the publication turn, not inside it")
  func startupActionsRunAfterThePublicationTurn() async throws {
    let held = SnippetWorkerHold()
    held.arm()
    let coordinator = SnippetsCoordinator(
      manager: held.manager(at: Self.url()), startup: ManualDeadline().gate())
    try await BoundedWait.until(held.hold.reached)
    var startupStillRunning: Bool?
    let fired = BoundedWait.Signal()
    coordinator.afterStartupPublished {
      // Nothing pending means the startup command (and its receipt) has already completed.
      startupStillRunning = coordinator.observeAcceptedTail {} != nil
      fired.fire()
    }
    held.hold.open()
    try await BoundedWait.until(fired)
    #expect(startupStillRunning == false, "the callback ran inside the startup publication turn")
  }

  @Test("A committed import is published once, to the list and to the drivers")
  func commitPublishes() async throws {
    let (coordinator, _) = await makeCoordinator()
    let existing = Snippet(trigger: "my email", expansion: "sam@example.com")
    #expect(await coordinator.save(existing))
    var published: [SnippetVocabulary] = []
    coordinator.onVocabularyChanged = { published.append($0) }
    let addition = Snippet(trigger: "sig", expansion: "Best,\nSam")

    let outcome = await coordinator.admitImport(plan(coordinator, additions: [addition])).result()

    guard case .committed(let receipt) = outcome else {
      Issue.record("expected .committed, got \(outcome)")
      return
    }
    #expect(receipt.addedIDs == [addition.id])
    #expect(coordinator.snippets.map(\.id) == [addition.id, existing.id])
    #expect(published.count == 1)
    #expect(published.first?.snippets.map(\.id) == [addition.id, existing.id])
    #expect(coordinator.errorMessage == nil)
  }

  @Test("An empty plan publishes nothing and touches no file")
  func emptyPlanPublishesNothing() async throws {
    let (coordinator, manager) = await makeCoordinator()
    let before = manager.load()
    var published = 0
    coordinator.onVocabularyChanged = { _ in published += 1 }

    let outcome = await coordinator.admitImport(plan(coordinator, additions: [])).result()

    guard case .committed(let receipt) = outcome else {
      Issue.record("expected .committed, got \(outcome)")
      return
    }
    #expect(receipt.addedIDs.isEmpty)
    #expect(published == 0)
    #expect(manager.load().generation == before.generation)
  }

  @Test("Confirm, an edit and a refresh admitted back to back publish in click order, each before its receipt")
  func importEditAndRefreshPublishInAdmissionOrder() async throws {
    let url = Self.url()
    let held = SnippetWorkerHold()
    let coordinator = SnippetsCoordinator(manager: held.manager(at: url))
    await coordinator.started()
    for starter in coordinator.snippets { await coordinator.delete(starter) }
    held.arm()
    var published: [[String]] = []
    coordinator.onVocabularyChanged = { published.append($0.snippets.map(\.trigger)) }

    // The import holds the worker; the edit and the refresh are admitted while it is held.
    let importing = coordinator.admitImport(
      plan(coordinator, additions: [Snippet(trigger: "imported", expansion: "a")]))
    try await BoundedWait.until(held.hold.reached)
    let editing = coordinator.admitSave(Snippet(trigger: "edited", expansion: "b"))
    let refreshing = coordinator.admitRefresh()
    #expect(published.isEmpty, "nothing publishes while the worker is held")
    var seenAtImportReceipt: [[String]]?
    importing.observe { _ in seenAtImportReceipt = published }
    held.hold.open()

    _ = await importing.result()
    #expect(await editing.result() == .saved)
    let refreshed = await refreshing.result()
    #expect(seenAtImportReceipt == [["imported"]], "the import published before its receipt")
    #expect(published == [["imported"], ["edited", "imported"]], "the refresh found no change")
    #expect(refreshed.snippets.map(\.trigger) == ["edited", "imported"])
  }

  @Test("A list changed during review is reported as stale, not as a failure, and writes nothing")
  func staleIsAnOutcome() async throws {
    let (coordinator, manager) = await makeCoordinator()
    let reviewedAgainst = coordinator.snippets
    // Another EnviousWispr process saves after the review was built.
    let other = SnippetsManager(fileURL: manager.storageURL)
    try other.upsert(Snippet(trigger: "elsewhere", expansion: "x"))
    var published = 0
    coordinator.onVocabularyChanged = { _ in published += 1 }

    let outcome = await coordinator.admitImport(
      SnippetsCoordinator.SnippetImportCommitPlan(
        baseline: reviewedAgainst, additions: [Snippet(trigger: "sig", expansion: "hi")])
    ).result()

    #expect(outcome == .stale)
    #expect(published == 0)
    #expect(coordinator.errorMessage == nil)
    #expect(manager.load().snippets.map(\.trigger) == ["elsewhere"])
  }

  @Test("Validation and store failures carry the coordinator's own sentences and never the page's error slot")
  func failuresAreMappedToSentences() async throws {
    let (coordinator, manager) = await makeCoordinator()
    #expect(await coordinator.save(Snippet(trigger: "my email", expansion: "sam@example.com")))

    let duplicate = await coordinator.admitImport(
      plan(coordinator, additions: [Snippet(trigger: "MY EMAIL", expansion: "other")])).result()
    #expect(duplicate == .failed(.validation(.duplicateTrigger(existing: "my email"))))
    if case .failed(let error) = duplicate {
      #expect(
        error.message
          == SnippetsCoordinator.message(
            for: SnippetValidationError.duplicateTrigger(existing: "my email")))
    }

    let baseline = coordinator.snippets
    try Self.newerVersionFile.write(to: manager.storageURL)
    let unreadable = await coordinator.admitImport(
      SnippetsCoordinator.SnippetImportCommitPlan(
        baseline: baseline, additions: [Snippet(trigger: "sig", expansion: "hi")])
    ).result()
    #expect(unreadable == .failed(.store(.existingFileUnreadable)))
    if case .failed(let error) = unreadable {
      #expect(
        error.message == SnippetsCoordinator.message(for: SnippetStoreError.existingFileUnreadable))
    }
    #expect(coordinator.errorMessage == nil)
    #expect(coordinator.storeUnreadable, "the banner state was published with the refusal")
  }

  @Test("A refresh against an unreadable file keeps the published list, shows the banner, and publishes nothing")
  func refreshAgainstUnreadableFileKeepsPublishedList() async throws {
    let (coordinator, manager) = await makeCoordinator()
    let existing = Snippet(trigger: "my email", expansion: "sam@example.com")
    #expect(await coordinator.save(existing))
    var published = 0
    coordinator.onVocabularyChanged = { _ in published += 1 }

    try Self.newerVersionFile.write(to: manager.storageURL)
    let refreshed = await coordinator.admitRefresh().result()

    #expect(refreshed.snippets.map(\.id) == [existing.id])
    #expect(coordinator.snippets.map(\.id) == [existing.id])
    #expect(coordinator.storeUnreadable)
    #expect(published == 0)
    #expect(manager.load().snippets.isEmpty, "load() reads it as empty; the refresh must not")

    // A missing file IS empty, and a refresh says so and clears the banner.
    try FileManager.default.removeItem(at: manager.storageURL)
    #expect(await coordinator.admitRefresh().result().snippets.isEmpty)
    #expect(published == 1 && coordinator.storeUnreadable == false)
  }

  @Test("A contended refresh adopts the writer's fresh disk state and publishes it")
  func refreshWaitsForAWriter() async throws {
    let url = Self.url()
    let fixture = RefreshLockFixture(url: url)
    let manager = SnippetsManager(fileURL: url, lockObserver: { flags, result, error in
      fixture.observe(flags: flags, result: result, error: error)
    })
    let coordinator = SnippetsCoordinator(manager: manager)
    await coordinator.started()
    for starter in coordinator.snippets { await coordinator.delete(starter) }
    let before = Snippet(trigger: "before", expansion: "x")
    try #require(await coordinator.save(before))
    let after = Snippet(trigger: "added by writer", expansion: "y")
    let data = try JSONEncoder().encode(SnippetsManager.StoredFile(
      version: SnippetsManager.currentVersion, keyword: "backslash", snippets: [after, before]))
    var published: [SnippetVocabulary] = []
    coordinator.onVocabularyChanged = { published.append($0) }
    // This binds the stale-backup outcome, not elapsed time inside the kernel syscall.
    // The observer releases the writer before acquisition; actual syscall blocking is not measured.
    fixture.arm()
    fixture.startWriter(data: data)
    var joined = false
    defer {
      fixture.release.signal()
      if joined == false { #expect(RefreshLockFixture.wait(fixture.finished)) }
    }
    try #require(RefreshLockFixture.wait(fixture.acquired), "holder acquisition never arrived")
    try #require(fixture.errors.isEmpty, "holder setup failed: \(fixture.errors)")

    let refreshed = await coordinator.admitRefresh().result()
    fixture.record("returned")
    joined = RefreshLockFixture.wait(fixture.finished)
    #expect(joined, "holder completion never arrived")
    #expect(fixture.errors.isEmpty, "fixture failures: \(fixture.errors)")
    #expect(refreshed.snippets.map(\.id) == [after.id, before.id])
    #expect(coordinator.snippets.map(\.id) == [after.id, before.id])
    #expect(published.count == 1)
    #expect(published.first?.snippets.map(\.id) == [after.id, before.id])
    #expect(fixture.trace == ["holder", "contended", "written", "acquired", "returned"])
  }

  @Test("Every store error has a sentence, including the stale one")
  func staleErrorHasASentence() {
    let sentence = SnippetsCoordinator.message(for: SnippetStoreError.listChangedDuringReview)
    #expect(sentence.contains("changed while you were reviewing"))
    #expect(sentence.contains("Nothing was imported"))
  }
}

/// Real lock orchestration: the observer receives no descriptor and cannot replace flock.
private final class RefreshLockFixture: @unchecked Sendable {
  let url: URL
  let acquired = DispatchSemaphore(value: 0)
  let release = DispatchSemaphore(value: 0)
  let finished = DispatchSemaphore(value: 0)
  private let state = NSLock()
  private var armed = false
  private var events: [String] = []
  private var failures: [String] = []

  init(url: URL) { self.url = url }

  func arm() { state.withLock { armed = true } }
  func record(_ event: String) { state.withLock { events.append(event) } }
  func fail(_ message: String) { state.withLock { failures.append(message) } }
  var trace: [String] { state.withLock { events } }
  var errors: [String] { state.withLock { failures } }

  // deadline-fallback: same five-second signal guard as CustomWordsManagerLockingTests.
  static func wait(_ signal: DispatchSemaphore, seconds: Double = 5) -> Bool {
    signal.wait(timeout: .now() + seconds) == .success
  }

  func startWriter(data: Data) {
    DispatchQueue.global().async { [self] in
      defer { finished.signal() }
      do {
        try DurableJSONFile.withExclusiveLock(on: url, blocking: true) {
          record("holder")
          acquired.signal()
          guard Self.wait(release) else {
            fail("writer release signal never arrived")
            return
          }
          try DurableJSONFile.write(data: data, to: url, tempPrefix: ".refresh-fixture")
          record("written")
        }
      } catch {
        fail("writer failed: \(error)")
        acquired.signal() // wake the caller so the setup error is reported, never hidden as a hang.
      }
    }
  }

  func observe(flags: Int32, result: Int32?, error: Int32?) {
    guard state.withLock({ armed }) else { return }
    if let result {
      if result == 0 {
        record("acquired")
        // Only the first acquisition is contended; the verification reread after it is not.
        state.withLock { armed = false }
      }
      else if flags & LOCK_NB != 0 {
        if result != -1 || error != EWOULDBLOCK { fail("unexpected nonblocking result") }
        release.signal()
      }
      return
    }
    let fd = Foundation.open(url.appendingPathExtension("lock").path, O_RDWR | O_CLOEXEC)
    guard fd >= 0 else {
      fail("could not open contention probe")
      release.signal()
      return
    }
    defer { close(fd) }
    let probe = flock(fd, LOCK_EX | LOCK_NB)
    let probeError = errno
    if probe == 0 { _ = flock(fd, LOCK_UN) }
    guard probe == -1, probeError == EWOULDBLOCK else {
      fail("writer did not actually hold the companion lock")
      release.signal()
      return
    }
    record("contended")
    // A nonblocking mutation must try while the holder remains locked; only its result releases it.
    if flags & LOCK_NB == 0 { release.signal() }
  }
}

@Suite("Refresh lock fixture deadlines (#3414)", .tags(.harnessContract))
struct RefreshLockFixtureDeadlineTests {
  @Test("An absent fixture signal expires rather than hanging")
  func missingSignalExpires() {
    #expect(RefreshLockFixture.wait(DispatchSemaphore(value: 0), seconds: 0.05) == false)
  }
}
