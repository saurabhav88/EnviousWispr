import Foundation
import Testing
import os

@testable import EnviousWisprLivePreview

/// #2145, #5123, #5167 — the whole locale-claim owner, driven against a fake macOS inventory.
///
/// This suite used to test the lock and the use registry in isolation while the transaction they
/// existed for ran against Apple's static API, where nothing could reach it. That is exactly how
/// #2145 shipped: every release the app issued was a no-op for two releases, and a green suite said
/// nothing about it, because the only double available recorded that a closure had been CALLED.
///
/// So the seam moved. `LocaleInventory` is injected, the fake below behaves the way the real
/// inventory was MEASURED to behave — including the parts that bite — and the properties asserted
/// here are the ones a user feels: a leaked place never blocks a download, a kept language keeps
/// its claim, and nothing changes while another copy of the app shares the list.
///
/// #5167 cases follow the plan's ordered rules (§5): (1) another copy → change nothing;
/// (2) protected → unchanged; (3) kept → held; (4) removal → released and forgotten on proof;
/// (5) no record → released; (6) absent or unknown → nothing.
@Suite(.tags(.productOutcome))
struct LocaleClaimsTests {

  // MARK: - The fake macOS inventory

  /// Models `AssetInventory` as measured on macOS 26.5, including its unhelpful parts.
  ///
  /// **`reserve` returning false is not failure** — it means "did not newly claim", which is what
  /// the real one returns for a locale already held. **`release` reports only that macOS acted**,
  /// and `refuseRelease` reproduces #2145's actual shipped behaviour: the call returns false and
  /// the claim stays put.
  private actor FakeInventory {
    private(set) var reserved: [String] = []
    private(set) var releaseCalls: [String] = []
    private(set) var reserveCalls: [String] = []

    var maximum = 5
    var refuseRelease: Set<String> = []
    /// Tags `reserve` refuses as already-claimed while `reserved` shows nothing (#4937's phantom).
    var phantom: Set<String> = []
    var phantomRefusals = Int.max
    /// Runs inside every `reserved()` read, so a test can observe who is inside the transaction.
    var onRead: (@Sendable () async -> Void)?
    /// Runs before every release acts, so a test can hold a release in flight.
    var onRelease: (@Sendable (String) async -> Void)?
    /// When true, every read comes back empty: macOS 26's dead table (#4937).
    var deadTable = false

    init(reserved: [String] = []) { self.reserved = reserved }

    func setMaximum(_ n: Int) { maximum = n }
    func setReserved(_ tags: [String]) { reserved = tags }
    func setRefuseRelease(_ tags: Set<String>) { refuseRelease = tags }
    func setPhantom(_ tags: Set<String>, refusals: Int = Int.max) {
      phantom = tags
      phantomRefusals = refusals
    }
    func setOnRead(_ hook: (@Sendable () async -> Void)?) { onRead = hook }
    func setOnRelease(_ hook: (@Sendable (String) async -> Void)?) { onRelease = hook }
    func setDeadTable(_ dead: Bool) { deadTable = dead }

    /// **Spelled the way the real inventory spells them: `en_US`, not `en-US`.** That spelling is
    /// the entire subject of #2145; a fake that returned the hyphenated form would let it pass.
    func readReserved() async -> [Locale] {
      if let onRead { await onRead() }
      if deadTable { return [] }
      return reserved.map { Locale(identifier: Locale(identifier: $0).identifier(.icu)) }
    }

    func doReserve(_ locale: Locale) async throws -> Bool {
      let tag = locale.identifier(.bcp47)
      reserveCalls.append(tag)
      if phantom.contains(tag) {
        if phantomRefusals != Int.max {
          phantomRefusals -= 1
          if phantomRefusals <= 0 { phantom.remove(tag) }
        }
        return false
      }
      if reserved.contains(tag) { return false }
      guard reserved.count < maximum else {
        throw NSError(domain: "SFSpeechErrorDomain", code: 11)
      }
      reserved.append(tag)
      return true
    }

    func doRelease(_ locale: Locale) async -> Bool {
      // The identifier, not the tag: the distinction #2145 turned on.
      let identifier = locale.identifier
      releaseCalls.append(identifier)
      if let onRelease { await onRelease(identifier) }
      guard
        let index = reserved.firstIndex(where: {
          Locale(identifier: $0).identifier(.icu) == identifier
        })
      else { return false }
      let tag = reserved[index]
      if refuseRelease.contains(tag) { return false }
      reserved.remove(at: index)
      return true
    }

    func inventory() -> LocaleInventory {
      LocaleInventory(
        reserved: { await self.readReserved() },
        reserve: { try await self.doReserve($0) },
        release: { await self.doRelease($0) },
        maximumReserved: { await self.maximum }
      )
    }
  }

  /// Other copies of the app, controlled by the test.
  private final class FakeCopies: @unchecked Sendable {
    private let state = OSAllocatedUnfairLock<(running: Bool, handlers: [@Sendable () -> Void])>(
      initialState: (false, []))

    var copies: AppCopies {
      AppCopies(
        otherCopyRunning: { self.state.withLock { $0.running } },
        observeExits: { handler in self.state.withLock { $0.handlers.append(handler) } })
    }

    func start() { state.withLock { $0.running = true } }

    /// The other copy exits: the probe says so, then every observer hears it.
    func exit() {
      let handlers = state.withLock { state -> [@Sendable () -> Void] in
        state.running = false
        return state.handlers
      }
      handlers.forEach { $0() }
    }
  }

  private func claims(
    _ fake: FakeInventory, store: KeptLocaleStore = .ephemeral(), copies: FakeCopies = FakeCopies()
  ) async -> LocaleClaims {
    LocaleClaims(keptStore: store, inventory: await fake.inventory(), copies: copies.copies)
  }

  /// One successful keep download, the way `ApplePackCatalog.install` drives it.
  private func keep(_ tag: String, on subject: LocaleClaims) async throws -> KeepCommit {
    let attempt = try await subject.beginKeepDownload(Locale(identifier: tag))
    return await subject.endKeepDownload(attempt, outcome: .installed)
  }

  /// A gate a fake release waits on, so a test can hold that release in flight.
  private final class Gate: @unchecked Sendable {
    private let (stream, continuation) = AsyncStream<Void>.makeStream()
    let entered = BoundedWait.Signal()
    func wait() async {
      entered.fire()
      for await _ in stream { break }
    }
    func open() { continuation.finish() }
  }

  /// One signal per wait the claim owner reports registering (`setTestEvents`).
  private final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var signals: [String: BoundedWait.Signal] = [:]
    func signal(_ name: String) -> BoundedWait.Signal {
      lock.withLock {
        if let existing = signals[name] { return existing }
        let made = BoundedWait.Signal()
        signals[name] = made
        return made
      }
    }
    var sink: @Sendable (String) -> Void { { self.signal($0).fire() } }
  }

  /// Runs `body` with a hang guard; on expiry opens `gate`, so a regression that makes `body`
  /// wait on the stalled release fails instead of hanging the run.
  private func bounded<T: Sendable>(
    _ gate: Gate, sourceLocation: SourceLocation = #_sourceLocation,
    _ body: @escaping @Sendable () async -> T
  ) async throws -> T {
    try await BoundedWait.result(
      of: Task { await body() }, onExpiry: { gate.open() }, sourceLocation: sourceLocation
    ).get()
  }

  /// A probe for "another copy", whose `call`-th answer waits on `gate` (the copy itself never runs).
  private func pausedProbe(call: Int, gate: Gate) -> AppCopies {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    return AppCopies(
      otherCopyRunning: {
        let n = calls.withLock { $0 += 1; return $0 }
        if n == call { await gate.wait() }
        return false
      },
      observeExits: { _ in })
  }

  // MARK: - Rule 5: a leftover no one kept is given back (the issue itself)

  @Test("A sweep gives back a claim no kept language explains, with the inventory's own spelling")
  func leftoverIsReleased() async {
    let fake = FakeInventory(reserved: ["de-DE"])
    let subject = await claims(fake)

    await subject.sweepNow()

    #expect(await fake.reserved.isEmpty, "a leaked place must come back")
    #expect(await fake.releaseCalls == ["de_DE"], "macOS matches on Locale.identifier (#2145)")
  }

  @Test("Five places full: three kept, two leftovers, one stuck; a new download still succeeds")
  func fivePlaceTableAdmitsADownload() async throws {
    let fake = FakeInventory(reserved: ["de-DE", "es-ES", "it-IT", "pt-BR", "nl-NL"])
    let store = KeptLocaleStore.ephemeral(["de-DE": .kept, "es-ES": .kept, "it-IT": .kept])
    let subject = await claims(fake, store: store)
    await fake.setRefuseRelease(["nl-NL"])  // macOS refuses Dutch; Portuguese alone frees the place

    #expect(try await keep("ja-JP", on: subject) == .kept)

    #expect(Set(await fake.reserved) == ["de-DE", "es-ES", "it-IT", "nl-NL", "ja-JP"])
    #expect(store.load().filter { $0.value == .kept }.count == 4)
  }

  @Test("Five places full and neither leftover can go: code 11, and the kept count stays three")
  func fivePlaceTableWithProtectedLeftovers() async throws {
    let fake = FakeInventory(reserved: ["de-DE", "es-ES", "it-IT", "pt-BR", "nl-NL"])
    let store = KeptLocaleStore.ephemeral(["de-DE": .kept, "es-ES": .kept, "it-IT": .kept])
    let subject = await claims(fake, store: store)
    let lease = await subject.beginUse(Locale(identifier: "pt-BR"))  // a live preview of Portuguese
    await fake.setRefuseRelease(["nl-NL"])  // macOS refuses Dutch

    await #expect {
      _ = try await subject.beginKeepDownload(Locale(identifier: "ja-JP"))
    } throws: { ($0 as NSError).code == 11 }

    let status = await subject.keptStatus(installed: ["de-DE", "es-ES", "it-IT"])
    #expect(status.count == 3, "never 'remove one first' for a place nobody kept")
    #expect(store.load().filter { $0.value == .kept }.count == 3)
    #expect(await fake.reserved.contains("pt-BR"), "a leased language is never released")
    if let lease { await subject.endUse(lease) }
  }

  // MARK: - Rule 3: kept is held

  @Test("A kept language's claim survives every sweep")
  func keptIsHeld() async {
    let fake = FakeInventory(reserved: ["hr-HR"])
    let store = KeptLocaleStore.ephemeral(["hr-HR": .kept])
    let subject = await claims(fake, store: store)

    await subject.sweepNow()

    #expect(await fake.reserved == ["hr-HR"], "macOS deletes the language once this claim goes")
    #expect(await fake.releaseCalls.isEmpty)
  }

  // MARK: - Rule 4: removal

  @Test("Remove gives the claim back and forgets the request")
  func removeReleases() async throws {
    let fake = FakeInventory()
    let store = KeptLocaleStore.ephemeral()
    let subject = await claims(fake, store: store)
    #expect(try await keep("hr-HR", on: subject) == .kept)

    #expect(await subject.remove(Locale(identifier: "hr-HR")) == .released)
    #expect(await fake.reserved.isEmpty)
    #expect(store.load().isEmpty)
  }

  @Test("A refused release keeps the Remove request, and its waiter still wakes")
  func refusedRemoveKeepsRequest() async throws {
    let fake = FakeInventory()
    let store = KeptLocaleStore.ephemeral()
    let subject = await claims(fake, store: store)
    let hr = Locale(identifier: "hr-HR")
    #expect(try await keep("hr-HR", on: subject) == .kept)
    await fake.setRefuseRelease(["hr-HR"])

    #expect(await subject.remove(hr) == .releaseRefused)
    #expect(store.load() == ["hr-HR": .removal], "the request stays for a later sweep")
    _ = try await BoundedWait.result(of: Task { await subject.waitUntilRemovalSettles(hr) })

    await fake.setRefuseRelease([])
    await subject.sweepNow()
    #expect(store.load().isEmpty, "the next sweep finishes it")
  }

  @Test("A preview that starts while Remove's pass reads Apple's list makes Remove defer")
  func previewStartingDuringRemoveDefers() async throws {
    let fake = FakeInventory()
    let subject = await claims(fake, store: .ephemeral())
    let hr = Locale(identifier: "hr-HR")
    #expect(try await keep("hr-HR", on: subject) == .kept)
    let gate = Gate()
    defer { gate.open() }
    await fake.setOnRead { await gate.wait() }
    let removing = Task { await subject.remove(hr) }
    try await BoundedWait.until(gate.entered)
    let lease = try #require(try await bounded(gate) { await subject.beginUse(hr) })
    await fake.setOnRead(nil)
    gate.open()
    #expect(try await BoundedWait.result(of: removing).get() == .deferred, "the sheet then watches for the pack to go")
    await subject.endUse(lease)
    _ = try await BoundedWait.result(of: Task { await subject.waitForQueuedSweeps() })
    #expect(await fake.reserved.isEmpty, "the preview's end gives the claim back")
  }

  @Test("Remove during a preview defers, and the preview's end gives the claim back")
  func removeDefersToTheLastLease() async throws {
    let fake = FakeInventory()
    let store = KeptLocaleStore.ephemeral()
    let subject = await claims(fake, store: store)
    let hr = Locale(identifier: "hr-HR")
    #expect(try await keep("hr-HR", on: subject) == .kept)
    let lease = try #require(await subject.beginUse(hr))

    #expect(await subject.remove(hr) == .deferred)
    #expect(await fake.reserved == ["hr-HR"], "a preview still reads it")

    // A foreground pass skips leased hr-HR, then stalls releasing pt-BR (sorted after it), holding
    // the transaction.
    await fake.setReserved(["hr-HR", "pt-BR"])
    let foreground = Gate()
    let queued = Gate()
    defer {
      foreground.open()
      queued.open()
    }
    await fake.setOnRelease { identifier in
      if identifier == "pt_BR" { await foreground.wait() }
      if identifier == "hr_HR" { await queued.wait() }
    }
    let events = Events()
    await subject.setTestEvents(events.sink)
    let holding = Task { await subject.sweepNow() }
    try await BoundedWait.until(foreground.entered)
    #expect(await fake.reserved.contains("hr-HR"), "the foreground pass skipped the leased tag")

    let settled = BoundedWait.Signal()
    let waiter = Task {
      await subject.waitUntilRemovalSettles(hr)
      settled.fire()
    }
    try await BoundedWait.until(events.signal("lock_queued"))  // queued ahead of the next pass
    try await bounded(foreground) { await subject.endUse(lease) }  // its sweep queues behind the waiter
    foreground.open()
    _ = try await BoundedWait.result(of: holding)

    // The foreground pass did not release hr-HR, so the waiter must register and stay pending.
    try await BoundedWait.until(events.signal("removal_waiter tag=hr-HR"))
    try await BoundedWait.until(queued.entered)  // the queued pass is releasing hr-HR now
    #expect(!events.signal("removal_settled tag=hr-HR").hasFired, "still pending until the queued pass settles it")
    queued.open()
    _ = try await BoundedWait.result(of: waiter)
    _ = try await BoundedWait.result(of: Task { await subject.waitForQueuedSweeps() })
    #expect(await fake.reserved.isEmpty)
    #expect(store.load().isEmpty)
  }

  @Test("A waiter for a language a pass skipped as in use waits for the pass that tries it")
  func skippedInUseWaiterWaitsForTheNextPass() async throws {
    let fake = FakeInventory()
    let store = KeptLocaleStore.ephemeral()
    let subject = await claims(fake, store: store)
    let hr = Locale(identifier: "hr-HR")
    #expect(try await keep("hr-HR", on: subject) == .kept)
    let lease = try #require(await subject.beginUse(hr))
    #expect(await subject.remove(hr) == .deferred)

    let events = Events()
    await subject.setTestEvents(events.sink)
    let settled = BoundedWait.Signal()
    let waiter = Task {
      await subject.waitUntilRemovalSettles(hr)
      settled.fire()
    }
    try await BoundedWait.until(events.signal("removal_waiter tag=hr-HR"))  // registered, lease live

    // A pass skips leased hr-HR, then stalls releasing pt-BR; the lease ends during that stall.
    await fake.setReserved(["hr-HR", "pt-BR"])
    let foreground = Gate()
    let queued = Gate()
    defer {
      foreground.open()
      queued.open()
    }
    await fake.setOnRelease { identifier in
      if identifier == "pt_BR" { await foreground.wait() }
      if identifier == "hr_HR" { await queued.wait() }
    }
    let holding = Task { await subject.sweepNow() }
    try await BoundedWait.until(foreground.entered)
    try await bounded(foreground) { await subject.endUse(lease) }
    foreground.open()
    _ = try await BoundedWait.result(of: holding)

    try await BoundedWait.until(queued.entered)  // the queued pass is releasing hr-HR now
    #expect(!events.signal("removal_settled tag=hr-HR").hasFired, "the skipping pass must not wake it")
    queued.open()
    _ = try await BoundedWait.result(of: waiter)
    _ = try await BoundedWait.result(of: Task { await subject.waitForQueuedSweeps() })
    #expect(await fake.reserved.isEmpty)
    #expect(store.load().isEmpty)
  }

  @Test("A re-download after Remove keeps the language again")
  func redownloadUndoesRemove() async throws {
    let fake = FakeInventory()
    let store = KeptLocaleStore.ephemeral()
    let subject = await claims(fake, store: store)
    let hr = Locale(identifier: "hr-HR")
    #expect(try await keep("hr-HR", on: subject) == .kept)
    let lease = try #require(await subject.beginUse(hr))
    #expect(await subject.remove(hr) == .deferred)

    #expect(try await keep("hr-HR", on: subject) == .kept)
    await subject.endUse(lease)
    _ = try await BoundedWait.result(of: Task { await subject.waitForQueuedSweeps() })

    #expect(await fake.reserved == ["hr-HR"], "the user asked to keep it again")
    #expect(store.load() == ["hr-HR": .kept])
  }

  // MARK: - Rule 6: an empty read proves nothing

  @Test("An empty read (macOS 26's dead table) releases nothing and forgets nothing")
  func unknownReadChangesNothing() async {
    let fake = FakeInventory(reserved: ["hr-HR", "de-DE"])
    await fake.setDeadTable(true)
    let store = KeptLocaleStore.ephemeral(["hr-HR": .removal])
    let subject = await claims(fake, store: store)

    await subject.sweepNow()

    #expect(await fake.releaseCalls.isEmpty)
    #expect(store.load() == ["hr-HR": .removal])
  }

  // MARK: - Rule 1: another copy of the app

  @Test("While another copy runs, nothing changes; when it exits, launch runs again")
  func otherCopyBlocksEveryMutation() async throws {
    let fake = FakeInventory(reserved: ["de-DE", "hr-HR"])
    let store = KeptLocaleStore.ephemeral(["hr-HR": .kept])
    let copies = FakeCopies()
    copies.start()
    let subject = await claims(fake, store: store, copies: copies)
    let swept = BoundedWait.Signal()
    await fake.setOnRelease { _ in swept.fire() }

    await subject.reconcileAtLaunch(copies: copies.copies, installed: { ["hr-HR"] })
    #expect(await fake.releaseCalls.isEmpty, "the other copy may be using de-DE")
    #expect(await subject.remove(Locale(identifier: "hr-HR")) == .releaseRefused)
    #expect(store.load() == ["hr-HR": .kept], "Remove saved nothing")
    await #expect(throws: KeepAdmissionError.otherCopyRunning) {
      _ = try await subject.beginKeepDownload(Locale(identifier: "fr-FR"))
    }
    #expect(await fake.reserveCalls.isEmpty, "refused before any Apple call")

    copies.exit()
    try await BoundedWait.until(swept)
    // The re-run finishes under the lock; a sweep queued behind it observes the result.
    await subject.sweepNow()
    #expect(await fake.reserved == ["hr-HR"], "the leftover goes once that copy has exited")
  }

  // MARK: - Rule 2: protection

  @Test("A leased language is never released, and its last end queues the release")
  func leaseProtectsThenReleases() async throws {
    let fake = FakeInventory(reserved: ["de-DE"])
    let subject = await claims(fake)
    let lease = try #require(await subject.beginUse(Locale(identifier: "de-DE")))

    await subject.sweepNow()
    #expect(await fake.reserved == ["de-DE"])

    await subject.endUse(lease)
    await subject.endUse(lease)  // a duplicate end is a no-op
    _ = try await BoundedWait.result(of: Task { await subject.waitForQueuedSweeps() })
    #expect(await fake.reserved.isEmpty)
    #expect(await subject.leaseCount("de-DE") == 0)
  }

  @Test("A lease is refused while that language's release is in flight, and never waits on it")
  func leaseRefusedDuringRelease() async throws {
    let fake = FakeInventory(reserved: ["de-DE"])
    let subject = await claims(fake)
    let gate = Gate()
    await fake.setOnRelease { _ in await gate.wait() }

    let sweeping = Task { await subject.sweepNow() }
    try await BoundedWait.until(gate.entered)
    // The release is suspended inside Apple; a preview must answer at once.
    #expect(try await bounded(gate) { await subject.beginUse(Locale(identifier: "de-DE")) } == nil)
    #expect(try await bounded(gate) { await subject.beginUse(Locale(identifier: "fr-FR")) } != nil)
    gate.open()
    _ = try await BoundedWait.result(of: sweeping)
    #expect(await subject.beginUse(Locale(identifier: "de-DE")) != nil, "free again afterwards")
  }

  @Test("endUse returns before its queued sweep finishes, and a trigger mid-pass runs one more")
  func queuedSweepNeverBlocksAndCoalesces() async throws {
    let fake = FakeInventory(reserved: ["zz-ZZ", "aa-AA"])
    let subject = await claims(fake)
    let gate = Gate()
    await fake.setOnRelease { identifier in
      if identifier == "zz_ZZ" { await gate.wait() }
    }
    let stalled = try #require(await subject.beginUse(Locale(identifier: "zz-ZZ")))
    // Sorted first, so the first pass meets it while still leased, before the stalled release.
    let early = try #require(await subject.beginUse(Locale(identifier: "aa-AA")))

    // Both ends must return while the release is stalled: a teardown never waits on a sweep.
    try await bounded(gate) { await subject.endUse(stalled) }  // aa-AA in use, then zz-ZZ stalls
    try await BoundedWait.until(gate.entered)
    try await bounded(gate) { await subject.endUse(early) }  // aa-AA was skipped: one more pass
    gate.open()
    _ = try await BoundedWait.result(of: Task { await subject.waitForQueuedSweeps() })

    #expect(await fake.reserved.isEmpty, "the second pass released aa-AA")
  }

  // MARK: - Download

  @Test("The limit refuses a new language, admits a kept one, and one download runs at a time")
  func admission() async throws {
    let fake = FakeInventory()
    await fake.setMaximum(2)  // limit 1
    let subject = await claims(fake)
    #expect(try await keep("hr-HR", on: subject) == .kept)

    await #expect(throws: KeepAdmissionError.limitReached) {
      _ = try await subject.beginKeepDownload(Locale(identifier: "ca-ES"))
    }
    let second = try await subject.beginKeepDownload(Locale(identifier: "hr-HR"))
    #expect(second.claim == .alreadyHeld, "a kept language's other module takes no new place")
    await #expect(throws: KeepAdmissionError.downloadInProgress) {
      _ = try await subject.beginKeepDownload(Locale(identifier: "ca-ES"))
    }
    #expect(await subject.remove(Locale(identifier: "hr-HR")) == .refusedInProgress)
    #expect(await subject.endKeepDownload(second, outcome: .installed) == .kept)
  }

  @Test("A failed, missing or cancelled download keeps nothing and gives its claim back")
  func failedDownloadReleases() async throws {
    for outcome in [InstallOutcome.failed, .missing, .cancelled] {
      let fake = FakeInventory()
      let store = KeptLocaleStore.ephemeral()
      let subject = await claims(fake, store: store)
      let attempt = try await subject.beginKeepDownload(Locale(identifier: "fr-FR"))
      #expect(await fake.reserved == ["fr-FR"])

      #expect(await subject.endKeepDownload(attempt, outcome: outcome) == .failed)
      #expect(store.load().isEmpty)
      #expect(await fake.reserved.isEmpty, "\(outcome): the sweep gives the claim back")
    }
  }

  @Test("A kept language's failed second module keeps its claim")
  func failedSecondModuleKeepsClaim() async throws {
    let fake = FakeInventory()
    let store = KeptLocaleStore.ephemeral()
    let subject = await claims(fake, store: store)
    #expect(try await keep("hr-HR", on: subject) == .kept)

    let attempt = try await subject.beginKeepDownload(Locale(identifier: "hr-HR"))
    #expect(await subject.endKeepDownload(attempt, outcome: .failed) == .failed)
    #expect(await fake.reserved == ["hr-HR"])
    #expect(store.load() == ["hr-HR": .kept])
  }

  @Test("A cancelled download keeps nothing even when cancelled during its last read")
  func cancelledDownloadDoesNotCommit() async throws {
    let fake = FakeInventory()
    let store = KeptLocaleStore.ephemeral()
    let subject = await claims(fake, store: store)
    let handle = OSAllocatedUnfairLock<Task<KeepCommit, any Error>?>(initialState: nil)
    let (start, go) = AsyncStream<Void>.makeStream()
    let task = Task {
      for await _ in start { break }
      let attempt = try await subject.beginKeepDownload(Locale(identifier: "fr-FR"))
      await fake.setOnRead { handle.withLock { $0 }?.cancel() }
      return await subject.endKeepDownload(attempt, outcome: .installed)
    }
    handle.withLock { $0 = task }
    go.yield()
    go.finish()
    let commit = try await task.value
    await fake.setOnRead(nil)

    #expect(commit == .failed)
    #expect(store.load().isEmpty)
    #expect(await fake.reserved.isEmpty)
    #expect(try await keep("fr-FR", on: subject) == .kept, "the admission was cleared")
  }

  @Test("A stale or duplicate completion changes nothing")
  func staleCompletionIgnored() async throws {
    let fake = FakeInventory()
    let store = KeptLocaleStore.ephemeral()
    let subject = await claims(fake, store: store)
    let first = try await subject.beginKeepDownload(Locale(identifier: "fr-FR"))
    #expect(await subject.endKeepDownload(first, outcome: .installed) == .kept)
    let revision = await subject.keptRevision

    #expect(await subject.endKeepDownload(first, outcome: .failed) == .failed)
    #expect(await subject.keptRevision == revision)
    #expect(store.load() == ["fr-FR": .kept])
    #expect(await fake.reserved == ["fr-FR"])
  }

  @Test("Every matched download end advances the revision (#5140)")
  func everyEndAdvancesRevision() async throws {
    let subject = await claims(FakeInventory())
    let before = await subject.keptRevision
    let attempt = try await subject.beginKeepDownload(Locale(identifier: "fr-FR"))
    _ = await subject.endKeepDownload(attempt, outcome: .failed)
    #expect(await subject.keptRevision != before)
  }

  @Test("A download that ends while another copy runs keeps nothing")
  func overlapAtEndKeepsNothing() async throws {
    let fake = FakeInventory()
    let store = KeptLocaleStore.ephemeral()
    let copies = FakeCopies()
    let subject = await claims(fake, store: store, copies: copies)
    let attempt = try await subject.beginKeepDownload(Locale(identifier: "fr-FR"))
    copies.start()

    #expect(await subject.confirmTransfer(attempt) == false, "no transfer starts during overlap")
    #expect(await subject.endKeepDownload(attempt, outcome: .installed) == .installedUnsecured)
    #expect(store.load().isEmpty)
    #expect(await fake.reserved == ["fr-FR"], "and nothing is released during overlap")
  }

  @Test("A kept language's second module that ends while another copy runs stays kept")
  func keptSecondModuleDuringOverlapStaysKept() async throws {
    let fake = FakeInventory(reserved: ["hr-HR"])
    let store = KeptLocaleStore.ephemeral(["hr-HR": .kept])
    let copies = FakeCopies()
    let subject = await claims(fake, store: store, copies: copies)
    let attempt = try await subject.beginKeepDownload(Locale(identifier: "hr-HR"))

    copies.start()  // a relocation handoff starts during the transfer
    #expect(await subject.endKeepDownload(attempt, outcome: .installed) == .kept)
    #expect(store.load() == ["hr-HR": .kept])
    #expect(await fake.reserved == ["hr-HR"])
  }

  @Test("A Remove another copy saves during a second-module download is never overwritten")
  func removeSavedDuringTransferWins() async throws {
    let fake = FakeInventory(reserved: ["hr-HR"])
    let store = KeptLocaleStore.ephemeral(["hr-HR": .kept])
    let subject = await claims(fake, store: store)
    let attempt = try await subject.beginKeepDownload(Locale(identifier: "hr-HR"))

    store.save(["hr-HR": .removal])  // another copy removes Croatian, then exits before releasing

    #expect(await subject.endKeepDownload(attempt, outcome: .installed) == .installedUnsecured)
    #expect(store.load()["hr-HR"] != .kept, "only Remove ends a keep, and it did")
    #expect(await fake.reserved.isEmpty, "the end-of-download sweep finishes that Remove")
  }

  @Test("A Remove another copy FINISHES during a second-module download is never undone")
  func removeFinishedDuringTransferWins() async throws {
    let fake = FakeInventory(reserved: ["hr-HR"])
    let store = KeptLocaleStore.ephemeral(["hr-HR": .kept])
    let subject = await claims(fake, store: store)
    let attempt = try await subject.beginKeepDownload(Locale(identifier: "hr-HR"))

    // Another copy removed Croatian and forgot it; the claim read at the end still sees the claim
    // that copy's release has not cleared yet.
    store.save([:])

    #expect(await subject.endKeepDownload(attempt, outcome: .installed) == .installedUnsecured)
    #expect(store.load()["hr-HR"] == nil, "the finished Remove stays finished")
    #expect(await fake.reserved.isEmpty, "the end-of-download sweep gives the leftover claim back")
  }

  @Test("macOS 26's dead table: the download runs unclaimed and ends installedUnsecured")
  func deadTableDownload() async throws {
    let fake = FakeInventory()
    await fake.setPhantom(["fr-FR"])
    let store = KeptLocaleStore.ephemeral()
    let subject = await claims(fake, store: store)

    let attempt = try await subject.beginKeepDownload(Locale(identifier: "fr-FR"))
    #expect(attempt.claim == .unclaimed)
    #expect(await fake.reserveCalls == ["fr-FR", "fr-FR"], "one retry, never a loop")
    #expect(await fake.releaseCalls.isEmpty, "the phantom is never released")
    #expect(await subject.endKeepDownload(attempt, outcome: .installed) == .installedUnsecured)
    #expect(store.load().isEmpty)
  }

  // MARK: - Launch and forced stops

  @Test("A forced stop mid-download leaves a claim the next launch gives back")
  func forcedStopDuringDownloadReplays() async throws {
    let fake = FakeInventory()
    let store = KeptLocaleStore.ephemeral()
    let first = await claims(fake, store: store)
    _ = try await first.beginKeepDownload(Locale(identifier: "fr-FR"))  // then the process dies

    let relaunched = await claims(fake, store: store)
    await relaunched.reconcileAtLaunch(copies: FakeCopies().copies, installed: { [] })

    #expect(await fake.reserved.isEmpty)
    #expect(store.load().isEmpty)
  }

  @Test("A forced stop right after a keep was saved: the next launch holds that claim")
  func forcedStopAfterKeepReplays() async throws {
    let fake = FakeInventory()
    let store = KeptLocaleStore.ephemeral()
    #expect(try await keep("fr-FR", on: await claims(fake, store: store)) == .kept)  // then dies

    await claims(fake, store: store).reconcileAtLaunch(
      copies: FakeCopies().copies, installed: { ["fr-FR"] })

    #expect(await fake.reserved == ["fr-FR"])
    #expect(store.load() == ["fr-FR": .kept])
  }

  @Test("A forced stop after Remove was saved but before the release: the next launch releases it")
  func forcedStopAfterRemoveSavedReplays() async throws {
    let fake = FakeInventory()
    let store = KeptLocaleStore.ephemeral()
    let first = await claims(fake, store: store)
    let hr = Locale(identifier: "hr-HR")
    #expect(try await keep("hr-HR", on: first) == .kept)
    _ = try #require(await first.beginUse(hr))
    #expect(await first.remove(hr) == .deferred)  // saved, claim still held; then the process dies

    await claims(fake, store: store).reconcileAtLaunch(
      copies: FakeCopies().copies, installed: { ["hr-HR"] })

    #expect(await fake.reserved.isEmpty)
    #expect(store.load().isEmpty)
  }

  @Test("A forced stop during a preview leaves nothing to release")
  func forcedStopDuringPreviewReplays() async throws {
    let fake = FakeInventory(reserved: ["hr-HR"])
    let store = KeptLocaleStore.ephemeral(["hr-HR": .kept])
    _ = try #require(await claims(fake, store: store).beginUse(Locale(identifier: "de-DE")))
    #expect(await fake.reserveCalls.isEmpty, "a preview takes no claim")  // then the process dies

    await claims(fake, store: store).reconcileAtLaunch(
      copies: FakeCopies().copies, installed: { ["hr-HR"] })

    #expect(await fake.releaseCalls.isEmpty)
    #expect(await fake.reserved == ["hr-HR"])
  }

  @Test("A keep saved by another copy survives this copy's next download")
  func otherCopysKeepSurvivesADownload() async throws {
    let fake = FakeInventory()
    let store = KeptLocaleStore.ephemeral()
    let copies = FakeCopies()
    let subject = await claims(fake, store: store, copies: copies)
    let attempt = try await subject.beginKeepDownload(Locale(identifier: "fr-FR"))

    // Meanwhile another copy keeps German, then exits.
    copies.start()
    store.save(store.load().merging(["de-DE": .kept]) { $1 })
    await fake.setReserved((await fake.reserved) + ["de-DE"])
    copies.exit()

    #expect(await subject.endKeepDownload(attempt, outcome: .installed) == .kept)
    await subject.sweepNow()
    #expect(store.load() == ["de-DE": .kept, "fr-FR": .kept], "German's entry survives")
    #expect(Set(await fake.reserved) == ["de-DE", "fr-FR"], "and so does its claim")
  }

  @Test("Launch re-takes a kept language's claim even while a preview uses it")
  func launchRetakesALeasedKeptLanguage() async throws {
    let fake = FakeInventory(reserved: ["ca-ES"])
    let store = KeptLocaleStore.ephemeral(["ca-ES": .kept, "hr-HR": .kept])
    let subject = await claims(fake, store: store)
    let lease = try #require(await subject.beginUse(Locale(identifier: "hr-HR")))

    await subject.reconcileAtLaunch(copies: FakeCopies().copies, installed: { ["ca-ES", "hr-HR"] })

    #expect(Set(await fake.reserved) == ["ca-ES", "hr-HR"], "the claim protects the preview's files")
    await subject.endUse(lease)
  }

  @Test("A keep another copy saved while a sweep read the list is held, not released")
  func sweepSeesAKeepSavedDuringItsRead() async throws {
    let fake = FakeInventory(reserved: ["de-DE"])
    let store = KeptLocaleStore.ephemeral()
    let subject = await claims(fake, store: store)
    let gate = Gate()
    defer { gate.open() }
    let reads = OSAllocatedUnfairLock(initialState: 0)
    await fake.setOnRead {
      if reads.withLock({ $0 += 1; return $0 }) == 1 { await gate.wait() }  // the sweep's first read
    }

    let sweeping = Task { await subject.sweepNow() }
    try await BoundedWait.until(gate.entered)
    store.save(["de-DE": .kept])  // another copy keeps German, then exits
    gate.open()
    _ = try await BoundedWait.result(of: sweeping)

    #expect(await fake.releaseCalls.isEmpty)
    #expect(await fake.reserved == ["de-DE"])
  }

  @Test("Launch does not re-take a language another copy removed while launch read the list")
  func launchSeesARemoveSavedDuringItsRead() async throws {
    let fake = FakeInventory(reserved: ["ca-ES"])
    let store = KeptLocaleStore.ephemeral(["ca-ES": .kept, "hr-HR": .kept])
    let subject = await claims(fake, store: store)
    let gate = Gate()
    defer { gate.open() }
    // Reads 1 and 2 are the launch sweep's (before, after); 3 is ca-ES's loop check; 4 is hr-HR's.
    let reads = OSAllocatedUnfairLock(initialState: 0)
    await fake.setOnRead {
      if reads.withLock({ $0 += 1; return $0 }) == 4 { await gate.wait() }
    }

    let launching = Task {
      await subject.reconcileAtLaunch(copies: FakeCopies().copies, installed: { ["ca-ES", "hr-HR"] })
    }
    try await BoundedWait.until(gate.entered)
    store.save(["ca-ES": .kept, "hr-HR": .removal])  // another copy removes Croatian, then exits
    gate.open()
    _ = try await BoundedWait.result(of: launching)

    #expect(await fake.reserveCalls.isEmpty, "the user's Remove wins")
    #expect(await fake.reserved == ["ca-ES"])
  }

  @Test("A download that another copy pushed past the limit keeps nothing and gives its claim back")
  func commitRechecksTheLimit() async throws {
    let fake = FakeInventory(reserved: ["de-DE", "es-ES", "it-IT"])
    let store = KeptLocaleStore.ephemeral(["de-DE": .kept, "es-ES": .kept, "it-IT": .kept])
    let subject = await claims(fake, store: store)
    let attempt = try await subject.beginKeepDownload(Locale(identifier: "fr-FR"))

    // During the transfer another copy keeps Dutch, then exits: four kept, the limit.
    store.save(store.load().merging(["nl-NL": .kept]) { $1 })
    await fake.setReserved((await fake.reserved) + ["nl-NL"])

    #expect(await subject.endKeepDownload(attempt, outcome: .installed) == .limitReached)
    #expect(store.load().filter { $0.value == .kept }.count == 4)
    #expect(store.load()["fr-FR"] == nil)
    #expect(Set(await fake.reserved) == ["de-DE", "es-ES", "it-IT", "nl-NL"], "French's claim went back")
  }

  @Test("No preview starts on a released language before its Remove record is settled")
  func leaseWaitsForTheRecordToSettle() async throws {
    let fake = FakeInventory(reserved: ["de-DE"])
    let store = KeptLocaleStore.ephemeral(["de-DE": .removal])
    let gate = Gate()
    defer { gate.open() }
    // Probe 1 is before de-DE; probe 2 is right after its acknowledged release.
    let subject = LocaleClaims(
      keptStore: store, inventory: await fake.inventory(), copies: pausedProbe(call: 2, gate: gate))
    let de = Locale(identifier: "de-DE")

    let sweeping = Task { await subject.sweepNow() }
    try await BoundedWait.until(gate.entered)
    #expect(await fake.reserved.isEmpty, "released, record not yet settled")
    #expect(try await bounded(gate) { await subject.beginUse(de) } == nil)
    gate.open()
    _ = try await BoundedWait.result(of: sweeping)

    #expect(store.load().isEmpty)
    #expect(await subject.beginUse(de) != nil, "free again once settled")
  }

  @Test("Launch gives back leftovers even with nothing kept, and keeps kept claims")
  func launchSweepsAlways() async {
    let fake = FakeInventory(reserved: ["en-US", "de-DE", "hr-HR"])
    let store = KeptLocaleStore.ephemeral(["hr-HR": .kept])
    let subject = await claims(fake, store: store)

    await subject.reconcileAtLaunch(copies: FakeCopies().copies, installed: { ["hr-HR"] })

    #expect(await fake.reserved == ["hr-HR"])
    let empty = FakeInventory(reserved: ["en-US"])
    await claims(empty).reconcileAtLaunch(copies: FakeCopies().copies, installed: { [] })
    #expect(await empty.reserved.isEmpty, "an empty record still sweeps")
  }

  @Test("Launch re-takes missing kept claims up to one short of the cap, and never drops a keep")
  func launchRetakesKept() async {
    let fake = FakeInventory()
    await fake.setMaximum(2)
    let store = KeptLocaleStore.ephemeral(["ca-ES": .kept, "hr-HR": .kept, "it-IT": .kept])
    let subject = await claims(fake, store: store)

    await subject.reconcileAtLaunch(
      copies: FakeCopies().copies, installed: { ["ca-ES", "hr-HR", "it-IT"] })

    #expect(await fake.reserved == ["ca-ES"], "one place stays free to download a kept language")
    #expect(store.load().count == 3, "never drops a keep")
  }

  @Test("A place freed by Remove goes to a kept language still waiting for one")
  func freedPlaceSecuresWaitingKept() async {
    let fake = FakeInventory()
    await fake.setMaximum(3)
    let store = KeptLocaleStore.ephemeral([
      "ca-ES": .kept, "es-ES": .kept, "hr-HR": .kept, "it-IT": .kept,
    ])
    let subject = await claims(fake, store: store)
    await subject.reconcileAtLaunch(
      copies: FakeCopies().copies, installed: { ["ca-ES", "es-ES", "hr-HR", "it-IT"] })
    #expect(await fake.reserved == ["ca-ES", "es-ES"])

    let result = await subject.remove(Locale(identifier: "es-ES"))

    #expect(result == .released)
    #expect(await fake.reserved == ["ca-ES", "hr-HR"], "macOS must not purge a kept language")
    #expect(store.load() == ["ca-ES": .kept, "hr-HR": .kept, "it-IT": .kept])
  }

  @Test("A download gets first use of the place its own sweep frees")
  func downloadReservesBeforeKeptRetake() async throws {
    let fake = FakeInventory()
    await fake.setMaximum(3)
    let store = KeptLocaleStore.ephemeral([
      "ca-ES": .kept, "es-ES": .kept, "hr-HR": .kept, "it-IT": .kept,
    ])
    let subject = await claims(fake, store: store)
    await subject.reconcileAtLaunch(
      copies: FakeCopies().copies, installed: { ["ca-ES", "es-ES", "hr-HR", "it-IT"] })
    // Later, a leftover fills the cap.
    await fake.setReserved(["ca-ES", "es-ES", "de-DE"])

    let attempt = try await subject.beginKeepDownload(Locale(identifier: "it-IT"))

    #expect(attempt.claim == .reserved)
    #expect(
      await fake.reserved == ["ca-ES", "es-ES", "it-IT"], "the download reserved before any re-take")
  }

  @Test("A Remove whose claim is already gone is cleared, but only on a read that lists something")
  func goneRemovalIsCleared() async {
    let fake = FakeInventory(reserved: ["ca-ES"])
    let store = KeptLocaleStore.ephemeral(["ca-ES": .kept, "hr-HR": .removal])
    await claims(fake, store: store).reconcileAtLaunch(
      copies: FakeCopies().copies, installed: { ["ca-ES"] })
    #expect(store.load() == ["ca-ES": .kept], "the list shows hr-HR is gone, so the Remove is done")

    let dead = FakeInventory(reserved: ["ca-ES"])
    await dead.setDeadTable(true)
    let deadStore = KeptLocaleStore.ephemeral(["ca-ES": .kept, "hr-HR": .removal])
    await claims(dead, store: deadStore).reconcileAtLaunch(
      copies: FakeCopies().copies, installed: { ["ca-ES"] })
    #expect(deadStore.load()["hr-HR"] == .removal, "an empty read proves nothing (#4937)")
  }

  @Test("A cap of one re-takes nothing, so its one place stays free for a download")
  func capOfOneRetakesNothing() async {
    let fake = FakeInventory()
    await fake.setMaximum(1)
    let store = KeptLocaleStore.ephemeral(["ca-ES": .kept, "hr-HR": .kept])
    await claims(fake, store: store).reconcileAtLaunch(
      copies: FakeCopies().copies, installed: { ["ca-ES"] })
    #expect(await fake.reserveCalls.isEmpty)
    #expect(store.load().count == 2, "never drops a keep")
  }

  @Test("A warm-up's end leaves a leftover for the session's end, but a pending Remove sweeps at once")
  func warmUpEndDoesNotSweepLeftovers() async throws {
    let fake = FakeInventory(reserved: ["de-DE"])
    let subject = await claims(fake, store: .ephemeral())
    let de = Locale(identifier: "de-DE")
    let warmUp = try #require(await subject.beginUse(de))
    await subject.endUse(warmUp, sweep: false)
    _ = try await BoundedWait.result(of: Task { await subject.waitForQueuedSweeps() })
    #expect(await fake.releaseCalls.isEmpty, "the session opening next must not meet a release")

    let session = try #require(await subject.beginUse(de))
    await subject.endUse(session)
    _ = try await BoundedWait.result(of: Task { await subject.waitForQueuedSweeps() })
    #expect(await fake.reserved.isEmpty, "the session's end gives the leftover back")

    let removed = FakeInventory(reserved: ["hr-HR"])
    let removing = await claims(removed, store: .ephemeral(["hr-HR": .removal]))
    let hr = Locale(identifier: "hr-HR")
    let lease = try #require(await removing.beginUse(hr))
    await removing.endUse(lease, sweep: false)
    _ = try await BoundedWait.result(of: Task { await removing.waitForQueuedSweeps() })
    #expect(await removed.reserved.isEmpty, "a Remove the user asked for is not held back")
  }

  @Test("Launch finishes an interrupted Remove, but not on an empty read")
  func launchReplaysRemoval() async {
    let fake = FakeInventory(reserved: ["hr-HR"])
    let store = KeptLocaleStore.ephemeral(["hr-HR": .removal])
    await claims(fake, store: store).reconcileAtLaunch(
      copies: FakeCopies().copies, installed: { [] })
    #expect(await fake.reserved.isEmpty)
    #expect(store.load().isEmpty)

    let dead = FakeInventory(reserved: ["hr-HR"])
    await dead.setDeadTable(true)
    let deadStore = KeptLocaleStore.ephemeral(["hr-HR": .removal])
    await claims(dead, store: deadStore).reconcileAtLaunch(
      copies: FakeCopies().copies, installed: { [] })
    #expect(deadStore.load() == ["hr-HR": .removal], "an empty read proves nothing (#4937)")
  }

  @Test("Download and Remove wait for the launch reconcile; previews never do")
  func launchGate() async throws {
    let fake = FakeInventory(reserved: ["de-DE"])
    let subject = LocaleClaims(
      keptStore: .ephemeral(), inventory: await fake.inventory(), copies: nil, waitsForLaunch: true)
    let events = Events()
    await subject.setTestEvents(events.sink)
    #expect(await subject.beginUse(Locale(identifier: "en-US")) != nil)

    let download = Task { try await subject.beginKeepDownload(Locale(identifier: "fr-FR")) }
    try await BoundedWait.until(events.signal("launch_waiter"))
    #expect(await fake.reserveCalls.isEmpty, "no download before launch has cleaned up")

    await subject.reconcileAtLaunch(copies: FakeCopies().copies, installed: { [] })
    _ = try await BoundedWait.result(of: download).get()
    #expect(await fake.reserved == ["fr-FR"], "the leftover went first")
  }

  @Test("No probe yet: a sweep cannot rule another copy out, so it changes nothing")
  func noProbeChangesNothing() async {
    let fake = FakeInventory(reserved: ["de-DE"])
    let subject = LocaleClaims(
      keptStore: .ephemeral(), inventory: await fake.inventory(), copies: nil)
    await subject.sweepNow()
    #expect(await fake.releaseCalls.isEmpty)
  }

  // MARK: - Exclusivity, asserted on the real transaction

  @Test("Only one caller is inside the claim transaction at a time")
  func transactionExcludesAcrossSuspensions() async throws {
    // An actor alone does NOT give this: it serialises calls but is reentrant at every await, and
    // the transaction suspends at every step. Measured before the lock existed: 12 callers inside
    // a section meant for 1.
    let occupancy = Occupancy()
    let fake = FakeInventory(reserved: (0..<12).map { "l\($0)-XX" })
    let subject = await claims(fake)
    await fake.setOnRead {
      await occupancy.enter()
      await Task.yield()
      await occupancy.leave()
    }

    await withTaskGroup(of: Void.self) { group in
      for _ in 0..<12 { group.addTask { await subject.sweepNow() } }
    }

    #expect(await occupancy.peak == 1, "peak occupancy inside the transaction must be 1")
    #expect(await occupancy.completed >= 12, "and every caller must actually have run")
  }

  private actor Occupancy {
    private(set) var inside = 0
    private(set) var peak = 0
    private(set) var completed = 0

    func enter() {
      inside += 1
      peak = max(peak, inside)
    }

    func leave() {
      inside -= 1
      completed += 1
    }
  }

  // MARK: - Structural guard, retargeted

  /// What the old guard protected — warm-up taking something and handing it back on EVERY exit —
  /// still needs protecting, and `prepare()` reaches the real Speech stack, so a behavioural test
  /// cannot see it. The exits are counted here instead (#5167: a lease, not a claim).
  @Test("Warm-up leases and hands back on every path")
  func prepareBalancesItsLease() throws {
    let source = LivePreviewNoAutoDownloadTests.codeOnly(
      try String(
        contentsOf: RepoRoot.url.appending(
          path: "Sources/EnviousWisprLivePreview/Engines/ApplePreviewRecognizer.swift"),
        encoding: .utf8))
    guard let start = source.range(of: "func prepare() async throws {"),
      let end = source.range(
        of: "private func leaseInstalledLanguage()", range: start.upperBound..<source.endIndex)
    else {
      Issue.record("prepare() not found — retarget this guard rather than deleting it")
      return
    }
    let body = String(source[start.upperBound..<end.lowerBound])
    #expect(body.components(separatedBy: "leaseInstalledLanguage()").count - 1 == 1)
    #expect(
      body.components(separatedBy: "LocaleClaims.shared.endUse(").count - 1 == 2,
      "one hand-back on the throwing path, one on the success path")
    #expect(!body.contains("LocaleClaims.shared.claim("), "warm-up takes no Apple claim")
  }
}

extension AppCopies {
  /// #5167: no other copy of the app ever runs. For tests and render harnesses that drive
  /// `LocaleClaims` without testing the same-app overlap rule.
  static let alone = AppCopies(otherCopyRunning: { false }, observeExits: { _ in })
}
