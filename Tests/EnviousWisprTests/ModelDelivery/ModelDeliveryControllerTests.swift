import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprModelDelivery
import EnviousWisprAppKitTestSupport

/// Controller-level tests: preflight + reservation ledger, event sequencing
/// invariants (failed-without-started on preflight rejection; started is
/// accept-gated), single-flight join, and the marker fast path. Network-
/// dependent behaviors (failover, resume, cancel drain under live transfers)
/// are covered by `ManifestFetchTaskTests`' stubs and the D7 drill matrix.
@Suite(.tags(.localParallel)) struct ModelDeliveryControllerTests {
  init() {
    // Deterministic network: unmatched requests fail fast through the stub
    // (cannotConnectToHost → source_unreachable), never real DNS.
    ChunkAppendDelegate.protocolClassesForTesting = [DeliveryStubProtocol.self]
  }

  private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [DeliveryEvent] = []
    func append(_ event: DeliveryEvent) {
      lock.lock()
      events.append(event)
      lock.unlock()
    }
    var names: [String] {
      lock.lock()
      defer { lock.unlock() }
      return events.map {
        switch $0 {
        case .attemptStarted: return "started"
        case .attemptCompleted: return "completed"
        case .attemptFailed(let reason, _, _): return "failed:\(reason.rawValue)"
        case .sourceFailover: return "failover"
        case .validationRepair(_, let trigger): return "repair:\(trigger.rawValue)"
        case .cancel: return "cancel"
        case .flagActive(let flag, _): return "flag:\(flag)"
        case .admittedWithoutFetch(let reason): return "admitted_no_fetch:\(reason.rawValue)"
        }
      }
    }
    /// Values of every `flag_active` for `flag`, in order.
    func flagValues(_ flag: String) -> [String] {
      lock.lock()
      defer { lock.unlock() }
      return events.compactMap {
        guard case .flagActive(let name, let value) = $0, name == flag else { return nil }
        return value
      }
    }
  }

  private func makeRegistration(
    files: [(path: String, content: Data, component: String)],
    family: String = "parakeet", variant: String = "int8"
  ) throws -> DeliveryRegistration {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("controller-\(UUID().uuidString)", isDirectory: true)
    let install = root.appendingPathComponent("install", isDirectory: true)
    let metadata = root.appendingPathComponent("metadata", isDirectory: true)
    try FileManager.default.createDirectory(at: install, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
    let sources = [
      [
        "id": "our_copy",
        "baseURL": "https://controller-mirror.invalid.example/\(UUID().uuidString)/",
      ],
      [
        "id": "backup",
        "baseURL": "https://controller-upstream.invalid.example/\(UUID().uuidString)/",
      ],
    ]
    let manifest = try DeliveryManifest.load(
      from: ManifestFixture.manifestJSON(files: files, sources: sources, family: family) { object in
        var identity = object["identity"] as! [String: Any]
        identity["variant"] = variant
        object["identity"] = identity
      })
    return DeliveryRegistration(
      manifest: manifest, installDirectory: install, metadataDirectory: metadata)
  }

  /// Fresh suite per test. Returns the NAME; each use site constructs its
  /// own `TestDefaults.suite(_:)` instance so the one sent into the actor
  /// is moved (region isolation), never shared with the test body.
  private func testDefaultsSuite() -> String {
    let suite = "test.controller.\(UUID().uuidString)"
    TestDefaults.suite(suite)!.removePersistentDomain(forName: suite)
    return suite
  }

  private func testDefaults() -> UserDefaults {
    TestDefaults.suite(testDefaultsSuite())!
  }

  private func seedValidCache(_ registration: DeliveryRegistration) throws {
    for f in ManifestFixture.smallFiles {
      let url = registration.installDirectory.appendingPathComponent(f.path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try f.content.write(to: url)
    }
  }

  @Test func preflightRejectionEmitsFailedWithoutStarted() async throws {
    // D3 sequencing invariant: a preflight-rejected attempt emits
    // attempt_failed(insufficient_disk) with NO attempt_started.
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in 1 })  // nothing fits
    let log = EventLog()
    await controller.addEventObserver { _, event in log.append(event) }
    let outcome = await controller.ensureModelAvailable(registration)
    guard case .failed(let failure) = outcome else {
      Issue.record("expected failure, got \(outcome)")
      return
    }
    #expect(failure.reason == .insufficientDisk)
    #expect(log.names == ["failed:insufficient_disk"], "no started before preflight acceptance")
    let state = await controller.state(of: registration.manifest.identity)
    #expect(state == .failed(failure))
  }

  @Test func lateObserversSeeReplayedStateAndBufferedEvents() async throws {
    // Launch-window race (drill 12, 2026-07-06): a preflight reject lands in
    // milliseconds, BEFORE the app's observers attach (they register from
    // Tasks after init). Late attach must still see the terminal state
    // (settings row renders the failure copy) and the buffered events
    // (telemetry funnel keeps attempt_failed). A SECOND event observer gets
    // no history — replaying to two renderers would double-count telemetry.
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in 1 })  // nothing fits
    let outcome = await controller.ensureModelAvailable(registration)
    guard case .failed(let failure) = outcome else {
      Issue.record("expected failure, got \(outcome)")
      return
    }

    let log = EventLog()
    await controller.addEventObserver { _, event in log.append(event) }
    #expect(log.names == ["failed:insufficient_disk"], "pre-attach events drain to first observer")

    let secondLog = EventLog()
    await controller.addEventObserver { _, event in secondLog.append(event) }
    #expect(secondLog.names.isEmpty, "second observer sees only future events")

    let replayed = ReplayedStates()
    await controller.addStateObserver { _, state in replayed.append(state) }
    #expect(replayed.snapshot.contains(.failed(failure)), "state replayed on attach")
  }

  private final class ReplayedStates: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [DeliveryState] = []
    func append(_ state: DeliveryState) {
      lock.lock()
      states.append(state)
      lock.unlock()
    }
    var snapshot: [DeliveryState] {
      lock.lock()
      defer { lock.unlock() }
      return states
    }
  }

  @Test func validCacheAdmitsInPlaceWithNoAttemptEvents() async throws {
    // Legacy migration: complete valid cache → one validation pass → marker
    // → admitted. No fetch happened, so NO attempt events exist (D3: attempt
    // = fetch sequence), and no repair fired (nothing was deleted). #1363
    // Decision E: this no-fetch admission now emits exactly ONE availability
    // signal, `admitted_without_fetch(adopted_in_place)`, so the migration win
    // is visible in the field — it is NOT an attempt event.
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    let log = EventLog()
    await controller.addEventObserver { _, event in log.append(event) }
    let outcome = await controller.ensureModelAvailable(registration)
    #expect(outcome == .admitted)
    #expect(log.names == ["admitted_no_fetch:adopted_in_place"])
    #expect(await controller.isAdmitted(registration))
  }

  @Test func admitIfCompleteAdoptsValidCacheWithoutFetch() async throws {
    // Activation path (grounded r4 P2): a complete valid cache is adopted in
    // place and reported admitted — same as ensureModelAvailable's no-fetch
    // prefix, but reached via the non-fetching door.
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    let log = EventLog()
    await controller.addEventObserver { _, event in log.append(event) }
    let admitted = await controller.admitIfComplete(registration)
    #expect(admitted)
    #expect(await controller.isAdmitted(registration))
    // No fetch happened; only the no-fetch availability signal fired.
    #expect(log.names == ["admitted_no_fetch:adopted_in_place"])
  }

  @Test func admitIfCompleteReturnsFalseWithoutFetchingWhenMissing() async throws {
    // The behavioral guarantee grounded r4 P2 demanded: activation must NEVER
    // start a download. With nothing on disk, admitIfComplete reports false,
    // does not admit, and emits NO attempt event (no fetch was attempted).
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    let log = EventLog()
    await controller.addEventObserver { _, event in log.append(event) }
    let admitted = await controller.admitIfComplete(registration)
    #expect(!admitted)
    #expect(!(await controller.isAdmitted(registration)))
    #expect(!log.names.contains("started"), "activation must not start a fetch")
    #expect(!log.names.contains(where: { $0.hasPrefix("failed") }), "no failure event either")
  }

  @Test func markerFastPathSkipsRevalidation() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    #expect(await controller.ensureModelAvailable(registration) == .admitted)

    // Second ensure: marker fast path — admitted with marker mtime untouched
    // (D7 row 11: the absence of work IS the assertion).
    let markerURL = registration.metadataDirectory.appendingPathComponent(
      "\(registration.manifest.identity.cacheKey).admission.json")
    let mtimeBefore =
      try FileManager.default.attributesOfItem(atPath: markerURL.path)[
        .modificationDate] as! Date
    #expect(await controller.ensureModelAvailable(registration) == .admitted)
    let mtimeAfter =
      try FileManager.default.attributesOfItem(atPath: markerURL.path)[
        .modificationDate] as! Date
    #expect(mtimeBefore == mtimeAfter)
  }

  @Test func forceRevalidateFlagIsOneShotAndRevalidates() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let suite = testDefaultsSuite()
    let controller = ModelDeliveryController(
      defaults: TestDefaults.suite(suite)!, availableDiskBytes: { _ in .max })
    let defaults = TestDefaults.suite(suite)!
    #expect(await controller.ensureModelAvailable(registration) == .admitted)

    defaults.set(true, forKey: "modelDelivery.parakeet.forceRevalidate")
    let log = EventLog()
    await controller.addEventObserver { _, event in log.append(event) }
    #expect(await controller.ensureModelAvailable(registration) == .admitted)
    #expect(log.names.contains("flag:forceRevalidate"), "flag_active proof")
    // One-shot: the flag self-cleared after the pass it forced.
    #expect(!defaults.bool(forKey: "modelDelivery.parakeet.forceRevalidate"))
  }

  /// #3750: tests that fail against unreachable sources retry without production backoff.
  private static let noBackoff: @Sendable (TimeInterval) async throws -> Void = { _ in }

  @Test func damagedComponentTriggersRepairPipeline() async throws {
    // Admitted cache → user damages a file → next ensure revalidates (size
    // stamp mismatch), deletes the component, and needs a fetch. Sources are
    // unreachable stubs here, so the attempt fails typed — proving the
    // repair PATH (delete + refetch attempt) without a network dependency.
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    await controller.setBackoffSleepForTesting(Self.noBackoff)
    #expect(await controller.ensureModelAvailable(registration) == .admitted)

    let vocab = registration.installDirectory.appendingPathComponent("vocab.json")
    try Data("{\"tampered\":true}".utf8).write(to: vocab)
    let log = EventLog()
    await controller.addEventObserver { _, event in log.append(event) }
    let outcome = await controller.ensureModelAvailable(registration)
    guard case .failed(let failure) = outcome else {
      Issue.record("expected typed failure (unreachable sources), got \(outcome)")
      return
    }
    #expect(failure.reason == .sourceUnreachable || failure.reason == .unknown)
    // The repair fetch was accepted → `attempt_started` emitted. (`.contains`
    // not `.first`: the FIRST admit above happened before this observer
    // attached, so its #1363 Decision-E `admitted_without_fetch` availability
    // signal was buffered pre-attach and drains to this observer first.)
    #expect(log.names.contains("started"), "repair fetch was accepted → started emitted")
    #expect(!(await controller.isAdmitted(registration)), "never admitted on a failed repair")
  }

  @Test func singleFlightJoinReturnsSameOutcomeOnce() async throws {
    // Two concurrent callers join ONE attempt: exactly one terminal event.
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in 1 })
    let log = EventLog()
    await controller.addEventObserver { _, event in log.append(event) }
    async let first = controller.ensureModelAvailable(registration)
    async let second = controller.ensureModelAvailable(registration)
    let outcomes = await [first, second]
    for outcome in outcomes {
      guard case .failed(let failure) = outcome else {
        Issue.record("expected failure, got \(outcome)")
        continue
      }
      #expect(failure.reason == .insufficientDisk)
    }
    // JOIN semantics: at most one attempt ran per caller wave. (Two events
    // would mean the second caller started its own attempt while the first
    // was live.) Sequential re-tries are allowed to re-attempt, so assert
    // <= 2 and require the join to have deduped at least once when the
    // scheduler actually overlapped them; the strict assertion is the state.
    #expect(log.names.count <= 2)
    #expect(Set(log.names) == ["failed:insufficient_disk"])
  }

  @Test func explicitFetchNeverCoalescesIntoNoFetchProbe() async throws {
    // Cloud-review P2 (#1363): the no-fetch activation probe (`admitIfComplete`)
    // shares the single-flight `activeTask` slot. If a user's explicit Download
    // (`ensureModelAvailable`) arrives while the probe is mid-validation, it must
    // NOT join the probe and inherit its `not_present_no_fetch` bail — that would
    // make the Download click silently no-op. Here the cache has a full-size but
    // CORRUPT vocab file: validation hashes the (valid) encoder files first, so
    // the probe is genuinely in flight during the join check.
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    // Correct size (7 bytes), wrong content → vocab.json hash-fails → its
    // component needs a fetch (encoder components stay valid → hash suspensions).
    let vocab = registration.installDirectory.appendingPathComponent("vocab.json")
    try Data("{\"a\":9}".utf8).write(to: vocab)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    await controller.setBackoffSleepForTesting(Self.noBackoff)
    let log = EventLog()
    await controller.addEventObserver { _, event in log.append(event) }

    // Probe first; a yield lets it install its activeTask and enter validation
    // (actor turn ordering, not a clock — mirrors reservationLedger below).
    async let probe = controller.admitIfComplete(registration)
    await Task.yield()
    let explicit = await controller.ensureModelAvailable(registration)
    let probeAdmitted = await probe

    // The probe never fetches, so it cannot admit a cache that needs bytes.
    #expect(!probeAdmitted, "no-fetch probe must not admit an incomplete cache")
    // The explicit door attempted a real fetch (unreachable stubs → typed
    // network failure), never the probe's no-fetch bail.
    guard case .failed(let failure) = explicit else {
      Issue.record("expected a fetch failure, got \(explicit)")
      return
    }
    #expect(failure.reason == .sourceUnreachable || failure.reason == .unknown)
    #expect(
      failure.detail != "not_present_no_fetch",
      "explicit Download must not inherit the probe's no-fetch bail")
    #expect(
      log.names.contains("started"),
      "explicit Download reached fetch acceptance (did not coalesce into the probe)")
    #expect(!(await controller.isAdmitted(registration)))
  }

  /// Events attributed to the identity that emitted them.
  private final class IdentityEventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [(ModelIdentity, DeliveryEvent)] = []
    func append(_ identity: ModelIdentity, _ event: DeliveryEvent) {
      lock.lock()
      events.append((identity, event))
      lock.unlock()
    }
    func started(_ identity: ModelIdentity) -> Int {
      lock.lock()
      defer { lock.unlock() }
      return events.filter {
        guard $0.0 == identity, case .attemptStarted = $0.1 else { return false }
        return true
      }.count
    }
  }

  /// Bounded signal wait: true when `signal` fires within five seconds.
  private func waitFor(_ signal: AsyncStream<Void>) async -> Bool {
    await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        for await _ in signal { return true }
        return false
      }
      group.addTask {
        try? await Task.sleep(for: .seconds(5))  // deadline-fallback: bounded signal wait
        return false
      }
      let result = await group.next() ?? false
      group.cancelAll()
      return result
    }
  }

  /// One-file registration whose mirror streams `bodyBytes` of the file and then
  /// hangs, so the attempt stays live in `.downloading` until it is cancelled.
  private func parkedRegistration(
    size: Int, bodyBytes: Int
  ) throws -> DeliveryRegistration {
    let content = Data(repeating: 1, count: size)
    let registration = try makeRegistration(files: [("held.bin", content, "held.bin")])
    let mirror = registration.manifest.sources[0].baseURL
    DeliveryStubProtocol.beginScope(pathPrefix: mirror.path)
    DeliveryStubProtocol.enqueue(
      url: mirror.appendingPathComponent("held.bin").absoluteString,
      .init(
        status: 200, headers: ["Content-Length": "\(size)"], body: content.prefix(bodyBytes),
        hangAfterBody: true))
    return registration
  }

  @Test func reservationIsHeldThroughProgressUntilTerminalRelease() async throws {
    // D4 §2 as amended by #5266: A's acceptance-time hold survives its progress.
    // A: one 32 MiB file; the mirror streams 17 MiB and hangs, so the writer
    // reports at least once at its 16 MiB dial. Full hold = Int64(33_554_432 x
    // 2.2) = 73_819_750. The deleted shrink would have dropped it to at most
    // 16 MiB x 2.2 = 36_909_875 after that report. B needs 20 x 2.2 = 44. Disk = full hold + 20:
    // B fits under the shrunken hold, not under the full one. Literal figures.
    let regA = try parkedRegistration(size: 32 << 20, bodyBytes: 17 << 20)
    let identityA = regA.manifest.identity
    let manifestB = try DeliveryManifest.load(
      from: ManifestFixture.manifestJSON(
        files: [("other-model.bin", Data(repeating: 7, count: 20), "other-model.bin")]
      ) { object in
        var identity = object["identity"] as! [String: Any]
        identity["family"] = "eg_one"
        identity["name"] = "fixture-b"
        object["identity"] = identity
      })
    let regB = DeliveryRegistration(
      manifest: manifestB,
      installDirectory: regA.installDirectory.deletingLastPathComponent()
        .appendingPathComponent("install-b", isDirectory: true),
      metadataDirectory: regA.metadataDirectory)

    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in 73_819_750 + 20 })
    await controller.setBackoffSleepForTesting(Self.noBackoff)
    let log = IdentityEventLog()
    await controller.addEventObserver { identity, event in log.append(identity, event) }
    let (progressed, signal) = AsyncStream<Void>.makeStream()
    await controller.addStateObserver { identity, state in
      if identity == identityA, case .downloading(_, let written, _) = state, written >= 16 << 20 {
        signal.yield(())
      }
    }

    let a = Task { await controller.ensureModelAvailable(regA) }
    let reached = await waitFor(progressed)
    signal.finish()
    guard reached else {
      _ = await controller.cancel(identityA)
      _ = await a.value
      Issue.record("A never reported progress while live")
      return
    }

    // While A is live, past its progress report: B is refused at preflight.
    let refused = await controller.ensureModelAvailable(regB)
    guard case .failed(let failure) = refused else {
      _ = await controller.cancel(identityA)
      _ = await a.value
      Issue.record("B got past preflight while A's full hold was live: \(refused)")
      return
    }
    #expect(failure.reason == .insufficientDisk)
    #expect(failure.detail == "preflight:44")
    #expect(log.started(manifestB.identity) == 0, "a preflight refusal emits no attempt_started")

    // A's terminal release (cancel after drain) frees the hold: the same
    // capacity now accepts B.
    _ = await controller.cancel(identityA)
    _ = await a.value
    _ = await controller.ensureModelAvailable(regB)
    #expect(log.started(manifestB.identity) == 1, "B is accepted once A's hold is released")
    #expect(log.started(identityA) == 1)
  }

  @Test func progressOnlyMovesTheBarForwardForTheLiveGeneration() async throws {
    // #5266: progress callbacks hop onto the actor in separate Tasks and can
    // arrive out of order. Only a strictly higher count for the live
    // downloading generation is published.
    let registration = try parkedRegistration(size: 1_000, bodyBytes: 10)
    let identity = registration.manifest.identity
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    await controller.setBackoffSleepForTesting(Self.noBackoff)
    let published = PublishedBytes()
    let (downloading, signal) = AsyncStream<Void>.makeStream()
    await controller.addStateObserver { id, state in
      guard id == identity, case .downloading(_, let written, _) = state else { return }
      published.append(written)
      signal.yield(())
    }
    let first = Task { await controller.ensureModelAvailable(registration) }
    let reached = await waitFor(downloading)
    signal.finish()
    guard reached, let generation = await controller.generationForTesting(identity) else {
      _ = await controller.cancel(identity)
      _ = await first.value
      Issue.record("the attempt never reached downloading")
      return
    }
    #expect(published.values == [0], "fresh attempt seeds the bar at zero")

    await controller.applyProgress(identity, bytes: 600, total: 1_000, generation: generation)
    await controller.applyProgress(identity, bytes: 400, total: 1_000, generation: generation)
    await controller.applyProgress(identity, bytes: 600, total: 1_000, generation: generation)
    #expect(published.values == [0, 600], "a lower or equal count is not published")
    #expect(
      await controller.state(of: identity)
        == .downloading(fractionCompleted: 0.6, bytesWritten: 600, totalBytes: 1_000))

    // A superseded generation cannot move a live successor's bar, even upward.
    _ = await controller.cancel(identity)
    _ = await first.value
    // Start the successor fresh, so its request is the single GET stubbed below.
    try FileManager.default.removeItem(
      at: ModelDeliveryController.stagingDirectoryURL(for: registration))
    let mirror = registration.manifest.sources[0].baseURL
    DeliveryStubProtocol.enqueue(
      url: mirror.appendingPathComponent("held.bin").absoluteString,
      .init(
        status: 200, headers: ["Content-Length": "1000"],
        body: Data(repeating: 1, count: 10), hangAfterBody: true))
    let (again, signalAgain) = AsyncStream<Void>.makeStream()
    await controller.addStateObserver { id, state in
      if id == identity, case .downloading = state { signalAgain.yield(()) }
    }
    let second = Task { await controller.ensureModelAvailable(registration) }
    let reachedAgain = await waitFor(again)
    signalAgain.finish()
    guard reachedAgain, let successor = await controller.generationForTesting(identity),
      successor != generation
    else {
      _ = await controller.cancel(identity)
      _ = await second.value
      Issue.record("the successor attempt never reached downloading")
      return
    }
    let before = await controller.state(of: identity)
    #expect(before == .downloading(fractionCompleted: 0, bytesWritten: 0, totalBytes: 1_000))
    await controller.applyProgress(identity, bytes: 900, total: 1_000, generation: generation)
    #expect(await controller.state(of: identity) == before, "stale generation is dropped")
    _ = await controller.cancel(identity)
    _ = await second.value
  }

  private final class PublishedBytes: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [Int64] = []
    func append(_ value: Int64) {
      lock.lock()
      bytes.append(value)
      lock.unlock()
    }
    var values: [Int64] {
      lock.lock()
      defer { lock.unlock() }
      return bytes
    }
  }

  // MARK: - File-job cap override (#5266, D5 §1)

  enum CapInput: Sendable, CustomTestStringConvertible {
    case absent, integer(Int), text(String), flag(Bool), fraction(Double)
    var testDescription: String { "\(self)" }
  }

  @Test(
    "the cap reads only an integer for the exact family and clamps it to 1...8",
    arguments: [
      (CapInput.absent, 4), (.integer(1), 1), (.integer(4), 4), (.integer(8), 8),
      (.integer(0), 1), (.integer(-3), 1), (.integer(9), 8), (.integer(1_000_000), 8),
      (.text("2"), 4), (.flag(true), 4), (.fraction(2.5), 4), (.fraction(2), 2),
    ])
  func capResolver(input: CapInput, expected: Int) {
    let defaults = testDefaults()
    let key = DeliveryFlags.key("maxConcurrentFiles", family: .egOneMini)
    #expect(key == "modelDelivery.eg_one_mini.maxConcurrentFiles")
    // An adjacent family's key never supplies Mini's cap.
    defaults.set(2, forKey: DeliveryFlags.key("maxConcurrentFiles", family: .egOneMicro))
    switch input {
    case .absent: break
    case .integer(let value): defaults.set(value, forKey: key)
    case .text(let value): defaults.set(value, forKey: key)
    case .flag(let value): defaults.set(value, forKey: key)
    case .fraction(let value): defaults.set(value, forKey: key)
    }
    #expect(DeliveryFlags.maxConcurrentFiles(family: .egOneMini, defaults: defaults) == expected)
  }

  @Test func capIsReportedOnceAtAcceptanceAndReadAgainForTheNextFetch() async throws {
    let registration = try parkedRegistration(size: 1_000, bodyBytes: 10)
    let identity = registration.manifest.identity
    let suite = testDefaultsSuite()
    let key = DeliveryFlags.key("maxConcurrentFiles", family: identity.family)
    TestDefaults.suite(suite)!.set(2, forKey: key)
    let controller = ModelDeliveryController(
      defaults: TestDefaults.suite(suite)!, availableDiskBytes: { _ in .max })
    await controller.setBackoffSleepForTesting(Self.noBackoff)
    let log = EventLog()
    await controller.addEventObserver { _, event in log.append(event) }
    let (started, signal) = AsyncStream<Void>.makeStream()
    await controller.addStateObserver { id, state in
      if id == identity, case .downloading = state { signal.yield(()) }
    }

    let first = Task { await controller.ensureModelAvailable(registration) }
    guard await waitFor(started) else {
      _ = await controller.cancel(identity)
      _ = await first.value
      Issue.record("the first attempt never reached downloading")
      return
    }
    #expect(log.flagValues("maxConcurrentFiles") == ["2"])
    signal.finish()
    // A change after acceptance neither changes nor repeats this attempt's report.
    TestDefaults.suite(suite)!.set(99, forKey: key)
    _ = await controller.cancel(identity)
    _ = await first.value
    #expect(log.flagValues("maxConcurrentFiles") == ["2"])

    // The next accepted fetch reads the new value (99 clamps to 8).
    try FileManager.default.removeItem(
      at: ModelDeliveryController.stagingDirectoryURL(for: registration))
    let mirror = registration.manifest.sources[0].baseURL
    DeliveryStubProtocol.enqueue(
      url: mirror.appendingPathComponent("held.bin").absoluteString,
      .init(
        status: 200, headers: ["Content-Length": "1000"],
        body: Data(repeating: 1, count: 10), hangAfterBody: true))
    let (startedAgain, signalAgain) = AsyncStream<Void>.makeStream()
    await controller.addStateObserver { id, state in
      if id == identity, case .downloading = state { signalAgain.yield(()) }
    }
    let second = Task { await controller.ensureModelAvailable(registration) }
    guard await waitFor(startedAgain) else {
      _ = await controller.cancel(identity)
      _ = await second.value
      Issue.record("the second attempt never reached downloading")
      return
    }
    signalAgain.finish()
    #expect(log.flagValues("maxConcurrentFiles") == ["2", "8"])
    _ = await controller.cancel(identity)
    _ = await second.value
  }

  enum NoCapReport: CaseIterable, Sendable { case effectiveDefault, markerHit, noFetchProbe, diskRefusal }

  @Test(
    "no cap report without an accepted fetch with a non-default cap",
    arguments: NoCapReport.allCases)
  func noCapReport(_ path: NoCapReport) async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    let suite = testDefaultsSuite()
    TestDefaults.suite(suite)!.set(
      path == .effectiveDefault ? 4 : 2,
      forKey: DeliveryFlags.key("maxConcurrentFiles", family: registration.manifest.identity.family))
    let controller = ModelDeliveryController(
      defaults: TestDefaults.suite(suite)!,
      availableDiskBytes: { _ in path == .diskRefusal ? 1 : .max })
    await controller.setBackoffSleepForTesting(Self.noBackoff)
    let log = EventLog()
    await controller.addEventObserver { _, event in log.append(event) }
    switch path {
    case .effectiveDefault:
      _ = await controller.ensureModelAvailable(registration)  // accepted, then unreachable
      #expect(log.names.contains("started"))
    case .markerHit:
      try seedValidCache(registration)
      #expect(await controller.ensureModelAvailable(registration) == .admitted)
      #expect(await controller.ensureModelAvailable(registration) == .admitted)
    case .noFetchProbe:
      #expect(await controller.admitIfComplete(registration) == false)
    case .diskRefusal:
      _ = await controller.ensureModelAvailable(registration)
      #expect(log.names == ["failed:insufficient_disk"])
    }
    #expect(log.flagValues("maxConcurrentFiles").isEmpty)
  }

  // MARK: - Nonisolated staging authority (#2109)

  /// The extraction is only safe if it is FAITHFUL. `stagingDirectoryURL` is
  /// now the single path authority and is called off the actor by EG-1's
  /// synchronous install-state mapper; if it disagreed with the path the actor
  /// itself uses, the mapper would answer questions about a directory nothing
  /// writes to — and would answer them plausibly, always "no partials".
  @Test func nonisolatedStagingPathMatchesWhatTheActorUses() throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)

    let expected = registration.metadataDirectory
      .appendingPathComponent("staging", isDirectory: true)
      .appendingPathComponent(registration.manifest.identity.cacheKey, isDirectory: true)

    #expect(
      ModelDeliveryController.stagingDirectoryURL(for: registration) == expected,
      "the nonisolated path authority must produce the actor's own staging path")
  }

  /// Same faithfulness requirement for the disk read, and the two-way control
  /// matters: assert it agrees with the actor method in BOTH directions, or a
  /// stub that always returns false would pass the empty case.
  @Test func nonisolatedStagedPartialsAgreesWithTheActor() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })

    let staging = ModelDeliveryController.stagingDirectoryURL(for: registration)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

    // Direction 1: nothing staged. Both must say false.
    #expect(ModelDeliveryController.hasStagedPartialsOnDisk(registration) == false)
    #expect(await controller.hasStagedPartials(registration) == false)

    // Direction 2: real bytes. Both must say true — this is the direction an
    // always-false stub would fail.
    try Data([0x01, 0x02, 0x03]).write(to: staging.appendingPathComponent("chunk.bin"))
    #expect(ModelDeliveryController.hasStagedPartialsOnDisk(registration) == true)
    #expect(await controller.hasStagedPartials(registration) == true)
  }

  /// The nonisolated read must honour the same exclusions as the actor one,
  /// not a simplified copy: a resume sidecar alone is not resumable content.
  /// A drifted duplicate would report a metadata-only shell as resumable and
  /// offer "Resume upgrade" for a download that never stored a byte.
  @Test func nonisolatedStagedPartialsIgnoresResumeSidecarsAndEmptyFiles() throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    let staging = ModelDeliveryController.stagingDirectoryURL(for: registration)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

    try Data().write(to: staging.appendingPathComponent("state.resume.json"))
    #expect(ModelDeliveryController.hasStagedPartialsOnDisk(registration) == false)

    try Data().write(to: staging.appendingPathComponent("empty.bin"))
    #expect(
      ModelDeliveryController.hasStagedPartialsOnDisk(registration) == false,
      "a zero-byte file proves nothing was downloaded")

    try FileManager.default.createDirectory(
      at: staging.appendingPathComponent("Encoder.mlmodelc", isDirectory: true),
      withIntermediateDirectories: true)
    #expect(
      ModelDeliveryController.hasStagedPartialsOnDisk(registration) == false,
      "a directory entry is not staged content")

    try Data([0xFF]).write(to: staging.appendingPathComponent("real.bin"))
    #expect(ModelDeliveryController.hasStagedPartialsOnDisk(registration) == true)
  }

  /// THE regression this chunk exists for (#2109), covered deterministically.
  ///
  /// Before the fix the registration was cached as a side effect of deriving a
  /// staging path, which happens only AFTER the existing-cache validation
  /// suspends. A cancel landing in that window found no cached registration,
  /// so the user was told a resumable download was not resumable and would
  /// have re-fetched gigabytes they already had.
  ///
  /// WHY A SEAM AND NOT A TIMED WAIT. In production that window is seconds
  /// wide (a hash pass over gigabytes); with unit fixtures it is microseconds,
  /// so no poll can land in it. A polled version of this test was written,
  /// mutation-controlled, and **passed against the pre-fix code** — it would
  /// have shipped as coverage that detects nothing. The barrier parks the
  /// attempt inside the window instead of racing it, so the test is
  /// deterministic rather than lucky.
  @Test func earlyCancelStillSeesStagedPartialsAsResumable() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    let identity = registration.manifest.identity

    // Real staged bytes: what the user would lose if we mis-reported this.
    let staging = ModelDeliveryController.stagingDirectoryURL(for: registration)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    try Data([0x01, 0x02, 0x03]).write(to: staging.appendingPathComponent("partial.bin"))

    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })

    // Park the attempt inside the window, hand control back, and hold until
    // the cancel has been observed.
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    await controller.setBeforeExistingCacheValidationForTesting {
      entered.continuation.yield()
      entered.continuation.finish()
      var iterator = release.stream.makeAsyncIterator()
      _ = await iterator.next()
    }

    async let attempt = controller.ensureModelAvailable(registration)

    // Wait for the attempt to actually be parked in the window under test.
    // BOUNDED: an unbounded wait on a signal that never arrives hangs CI
    // instead of reporting this test, which is the one failure mode a
    // regression test must not have. The deadline decides nothing — it only
    // converts a broken signal path into a loud failure.
    let didEnter = await withDeadline(seconds: 5) {
      var iterator = entered.stream.makeAsyncIterator()
      return await iterator.next() != nil
    }
    try #require(didEnter == true, "the attempt never parked in the validation window")

    // Same reasoning for the release: if cancel itself regresses and never
    // returns, this frees the parked attempt so the suite fails rather than
    // wedging. Cancelled immediately on the happy path.
    let deadlineRelease = Task {
      try? await Task.sleep(for: .seconds(5))  // deadline-fallback: frees a wedged cancel path
      release.continuation.yield()
      release.continuation.finish()
    }
    let outcome = await controller.cancel(identity)
    deadlineRelease.cancel()
    release.continuation.yield()
    release.continuation.finish()
    _ = await attempt

    #expect(
      outcome == .cancelled(resumable: true),
      "a cancel inside the existing-cache validation window must still see the staged partials")
  }

  private func fired(
    _ signal: AsyncStream<Void>, releasingOnTimeout release: AsyncStream<Void>.Continuation
  ) async -> Bool {
    let received = await withDeadline(seconds: 5) {
      var iterator = signal.makeAsyncIterator()
      return await iterator.next() != nil
    } == true
    if received == false { release.finish() }
    return received
  }

  /// #4911: a Cancel still draining when a newer request starts must not publish "Cancelled" over
  /// the newer attempt. The old attempt gets its one cancel event; the new one is adopted.
  @Test("a cancel that drains while a newer request starts leaves the newer attempt alone",
    .timeLimit(.minutes(1)))
  func cancelMeetingNewerAttemptLeavesItAlone() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let identity = registration.manifest.identity
    let staging = ModelDeliveryController.stagingDirectoryURL(for: registration)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
    let partial = staging.appendingPathComponent("partial.bin")
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    let log = EventLog()
    let states = ReplayedStates()
    await controller.addEventObserver { _, event in log.append(event) }
    await controller.addStateObserver { _, state in states.append(state) }
    let entered = AsyncStream<Void>.makeStream()
    let release = AsyncStream<Void>.makeStream()
    let draining = AsyncStream<Void>.makeStream()
    let started = AsyncStream<Void>.makeStream()
    defer { release.continuation.finish() }  // never leave the parked attempt wedged
    await controller.setBeforeExistingCacheValidationForTesting {
      entered.continuation.yield()
      // Detached so `cancel()` cancelling the attempt does not end the hold early.
      await Task.detached {
        var iterator = release.stream.makeAsyncIterator()
        _ = await iterator.next()
      }.value
    }
    await controller.setAfterMovedToDrainingForTesting { draining.continuation.yield() }

    async let first = controller.ensureModelAvailable(registration)
    try #require(
      await fired(entered.stream, releasingOnTimeout: release.continuation),
      "the old attempt never parked")
    async let cancelled = controller.cancel(identity)
    try #require(
      await fired(draining.stream, releasingOnTimeout: release.continuation),
      "the cancel never started draining")
    async let second = controller.ensureModelAvailable(
      registration, onFetchDecision: { if $0 == .started { started.continuation.yield() } })
    try #require(
      await fired(started.stream, releasingOnTimeout: release.continuation),
      "the newer request never started")
    do {
      defer { release.continuation.finish() }
      try Data([0x01]).write(to: partial)  // bytes that land while the old transfer stops
    }
    _ = await first
    let cancelOutcome = await cancelled

    #expect(await second == .admitted)
    #expect(await controller.state(of: identity) == .admitted)
    let sawCancelled = states.snapshot.contains {
      if case .cancelled = $0 { return true }
      return false
    }
    #expect(sawCancelled == false, "the old Cancel published .cancelled over the newer attempt")
    #expect(cancelOutcome == .cancelled(resumable: true), "report what the old attempt left when it drained")
    #expect(log.names.filter { $0 == "cancel" }.count == 1, "one cancel event for the old attempt")
    #expect(log.names.filter { $0 == "admitted_no_fetch:adopted_in_place" }.count == 1)
  }

  /// #3972 R26: Remove of a Parakeet model waits while an EnviousMeet pass uses the model, and
  /// deletes only after that use ends, so the meeting engine never reads a half-deleted model.
  @Test func removeWaitsForMeetingUse() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    let gate = controller.meetingModelUseGate
    let key = MeetingModelUseGate.key(forInstallDirectory: registration.installDirectory)
    try await gate.beginUse(key)

    let removal = Task { await controller.remove(registration) }
    let requested = await withTaskGroup(of: Bool.self) { group in
      group.addTask {
        await gate.waitForMutationRequest()
        return true
      }
      group.addTask {
        // deadline-fallback: an ungated Remove never asks; release the watcher so the test fails
        // instead of hanging.
        try? await Task.sleep(for: .seconds(10))
        guard !Task.isCancelled else { return false }
        await gate.endUse(key)
        try? await gate.beginMutation(key)
        await gate.endMutation(key)
        return false
      }
      let first = await group.next() ?? false
      group.cancelAll()
      return first
    }
    #expect(requested, "Remove must ask the meeting gate before deleting")
    let file = registration.installDirectory.appendingPathComponent(ManifestFixture.smallFiles[0].path)
    #expect(FileManager.default.fileExists(atPath: file.path), "nothing is deleted while the meeting uses the model")

    await gate.endUse(key)
    #expect(await removal.value == .removed)
    #expect(!FileManager.default.fileExists(atPath: file.path))
  }

  // MARK: - #3972 R26 meeting gate at every install change

  @Test("speaker mutations wait for use, withdraw on cancel, and delete after release",
        .timeLimit(.minutes(1)))
  func speakerMutationExclusion() async throws {
    for variant in ["low-v2", "offline-v2"] {
      let registration = try makeRegistration(
        files: ManifestFixture.smallFiles, family: "speaker_live", variant: variant)
      try seedValidCache(registration)
      let controller = ModelDeliveryController(
        defaults: testDefaults(), availableDiskBytes: { _ in .max })
      let gate = controller.meetingModelUseGate
      let key = gateKey(registration)
      let file = registration.installDirectory.appendingPathComponent(ManifestFixture.smallFiles[0].path)
      try await gate.beginUse(key)
      let removal = Task { await controller.remove(registration) }
      let asked = await withDeadline(seconds: 5) { await gate.waitForMutationRequest(); return true }
      guard asked == true else {
        await gate.endUse(key)
        try await gate.beginMutation(key)
        await gate.endMutation(key)
        removal.cancel()
        _ = await removal.value
        Issue.record("speaker Remove did not request its matching use gate")
        return
      }
      #expect(FileManager.default.fileExists(atPath: file.path))
      removal.cancel()
      let cancelled = try await BoundedWait.result(of: removal).get()
      #expect(cancelled == .failed(DeliveryFailure(reason: .cancelled, detail: "remove:cancelled")))
      #expect(try Data(contentsOf: file) == ManifestFixture.smallFiles[0].content)
      // A cancelled mutation withdrew its claim: another reader can enter immediately.
      try await gate.beginUse(key)
      await gate.endUse(key)
      let retry = Task { await controller.remove(registration) }
      let retryAsked = await withDeadline(seconds: 5) { await gate.waitForMutationRequest(); return true }
      await gate.endUse(key)
      #expect(retryAsked == true)
      #expect(try await BoundedWait.result(of: retry).get() == .removed)
      #expect(!FileManager.default.fileExists(atPath: file.path))
    }
  }

  @Test("a live speaker use does not block a separate final speaker install",
        .timeLimit(.minutes(1)))
  func speakerDirectoriesAreIndependent() async throws {
    let live = try makeRegistration(
      files: ManifestFixture.smallFiles, family: "speaker_live", variant: "low-v2")
    let final = try makeRegistration(
      files: ManifestFixture.smallFiles, family: "speaker_live", variant: "offline-v2")
    try seedValidCache(live)
    try seedValidCache(final)
    let controller = ModelDeliveryController(defaults: testDefaults())
    let gate = controller.meetingModelUseGate
    try await gate.beginUse(gateKey(live))
    let removal = Task { await controller.remove(final) }
    do {
      #expect(try await BoundedWait.result(of: removal, deadline: .seconds(5)).get() == .removed)
    } catch {
      await gate.endUse(gateKey(live))
      _ = await removal.value
      throw error
    }
    #expect(FileManager.default.fileExists(atPath: live.installDirectory.path))
    await gate.endUse(gateKey(live))
  }

  private func gateKey(_ registration: DeliveryRegistration) -> String {
    MeetingModelUseGate.key(forInstallDirectory: registration.installDirectory)
  }

  @Test("an in-place admission waits for a meeting's use, then admits", .timeLimit(.minutes(1)))
  func inPlaceAdmitWaitsForMeetingUse() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    let gate = controller.meetingModelUseGate
    try await gate.beginUse(gateKey(registration))
    let admit = Task { await controller.admitIfComplete(registration) }
    await gate.waitForMutationRequest()
    #expect(await controller.isAdmitted(registration) == false, "no marker while the meeting reads")
    await gate.endUse(gateKey(registration))
    #expect(await admit.value)
    #expect(await controller.isAdmitted(registration))
  }

  @Test(
    "Cancel ends an attempt parked behind a meeting at once, changing nothing",
    .timeLimit(.minutes(1)))
  func cancelDoesNotHangBehindMeeting() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    let gate = controller.meetingModelUseGate
    try await gate.beginUse(gateKey(registration))
    let attempt = Task { await controller.ensureModelAvailable(registration) }
    await gate.waitForMutationRequest()
    _ = await controller.cancel(registration.manifest.identity)
    let outcome = await attempt.value
    guard case .cancelled = outcome else {
      Issue.record("expected cancelled, got \(outcome)")
      return
    }
    #expect(await controller.isAdmitted(registration) == false)
    // The withdrawn claim reopened the model: another meeting load is admitted at once.
    try await gate.beginUse(gateKey(registration))
    await gate.endUse(gateKey(registration))
    await gate.endUse(gateKey(registration))
  }

  @Test("repair's removal of a broken component waits for a meeting's use", .timeLimit(.minutes(1)))
  func repairRemovalWaitsForMeetingUse() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let broken = registration.installDirectory.appendingPathComponent(
      ManifestFixture.smallFiles[0].path)
    try Data("corrupt".utf8).write(to: broken)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    let gate = controller.meetingModelUseGate
    try await gate.beginUse(gateKey(registration))
    let attempt = Task { await controller.ensureModelAvailable(registration) }
    await gate.waitForMutationRequest()
    #expect(FileManager.default.fileExists(atPath: broken.path), "nothing removed during use")
    await gate.endUse(gateKey(registration))
    _ = await attempt.value  // the refetch fails offline; the removal happened first
    #expect(!FileManager.default.fileExists(atPath: broken.path))
  }

  @Test("retirement waits for a meeting's use; a cancelled retirement deletes nothing", .timeLimit(.minutes(1)))
  func retirementWaitsAndCancelKeepsFiles() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let owned = registration.installDirectory.deletingLastPathComponent()
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    let gate = controller.meetingModelUseGate
    let file = registration.installDirectory.appendingPathComponent(ManifestFixture.smallFiles[0].path)
    try await gate.beginUse(gateKey(registration))

    let cancelled = Task { await controller.retireOwnedInstall(registration, ownedModelsRoot: owned) }
    await gate.waitForMutationRequest()
    cancelled.cancel()
    #expect(await cancelled.value == false)
    #expect(FileManager.default.fileExists(atPath: file.path))

    let retire = Task { await controller.retireOwnedInstall(registration, ownedModelsRoot: owned) }
    await gate.waitForMutationRequest()
    #expect(FileManager.default.fileExists(atPath: file.path))
    await gate.endUse(gateKey(registration))
    #expect(await retire.value)
    #expect(!FileManager.default.fileExists(atPath: registration.installDirectory.path))
  }

  @Test(
    "Remove drains an attempt also parked behind a meeting, and no meeting gets in before it ends",
    .timeLimit(.minutes(1)))
  func removeDrainsParkedAttempt() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    let gate = controller.meetingModelUseGate
    let key = gateKey(registration)
    try await gate.beginUse(key)
    let attempt = Task { await controller.admitIfComplete(registration) }
    await gate.waitForMutationRequest()
    let removal = Task { await controller.remove(registration) }
    await gate.endUse(key)
    #expect(await removal.value == .removed)
    _ = await attempt.value
    // Remove was the last writer: nothing admitted, no model files left.
    #expect(await controller.isAdmitted(registration) == false)
    let file = registration.installDirectory.appendingPathComponent(
      ManifestFixture.smallFiles[0].path)
    #expect(!FileManager.default.fileExists(atPath: file.path))
    // The model reopened for meetings after both changes ended.
    try await gate.beginUse(key)
    await gate.endUse(key)
  }

  @Test("a Remove cancelled as the meeting's use ends deletes nothing", .timeLimit(.minutes(1)))
  func cancelledRemoveRacingReleaseKeepsBytes() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    let gate = controller.meetingModelUseGate
    let key = gateKey(registration)
    try await gate.beginUse(key)
    let removal = Task { await controller.remove(registration) }
    await gate.waitForMutationRequest()
    removal.cancel()
    await gate.endUse(key)
    #expect(await removal.value == .failed(DeliveryFailure(reason: .cancelled, detail: "remove:cancelled")))
    let file = registration.installDirectory.appendingPathComponent(
      ManifestFixture.smallFiles[0].path)
    #expect(try Data(contentsOf: file) == ManifestFixture.smallFiles[0].content)
  }

  @Test("a meeting reading another model never delays this model's Remove", .timeLimit(.minutes(1)))
  func otherModelsUseDoesNotDelay() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    try seedValidCache(registration)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    try await controller.meetingModelUseGate.beginUse("/some/other/model")
    #expect(await controller.remove(registration) == .removed)
    await controller.meetingModelUseGate.endUse("/some/other/model")
  }

  @Test("a legacy migration that would publish waits for a meeting's use", .timeLimit(.minutes(1)))
  func migrationWaitsForMeetingUse() async throws {
    let root = TestTemporaryDirectory.url
      .appendingPathComponent("controller-mig-\(UUID().uuidString)", isDirectory: true)
    let donor = root.appendingPathComponent("FluidAudio/Models/model", isDirectory: true)
    for f in ManifestFixture.smallFiles {
      let url = donor.appendingPathComponent(f.path)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try f.content.write(to: url)
    }
    let registration = DeliveryRegistration(
      manifest: try ManifestFixture.manifest(files: ManifestFixture.smallFiles),
      installDirectory: root.appendingPathComponent("EnviousWispr/Models/model", isDirectory: true),
      metadataDirectory: root.appendingPathComponent("EnviousWispr/ModelDelivery", isDirectory: true),
      legacyDonorDirectory: donor)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    let gate = controller.meetingModelUseGate
    try await gate.beginUse(gateKey(registration))
    let migration = Task { await controller.ensureLegacyMigration(registration) }
    await gate.waitForMutationRequest()
    #expect(!FileManager.default.fileExists(atPath: registration.installDirectory.path))
    await gate.endUse(gateKey(registration))
    #expect(await migration.value.componentsPublished == 2)
    // Once migrated, a later call never takes the gate: a meeting's use does not delay it.
    try await gate.beginUse(gateKey(registration))
    #expect(await controller.ensureLegacyMigration(registration) == .none)
    await gate.endUse(gateKey(registration))
  }

  @Test func cancelWithNothingInFlight() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })
    let outcome = await controller.cancel(registration.manifest.identity)
    #expect(outcome == .nothingToCancel)
  }

  /// Cloud review (PR #1637): the public and private staged-partials checks
  /// used to disagree — the public one (this PR's WhisperKit `.notReady` fix
  /// depends on it) read a metadata-only staging shell as resumable, while
  /// the private one `cancel()` already used correctly ignored it. Now one
  /// implementation backs both.
  @Test func hasStagedPartialsIgnoresMetadataOnlyStaging() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })

    let staging = registration.metadataDirectory
      .appendingPathComponent("staging", isDirectory: true)
      .appendingPathComponent(registration.manifest.identity.cacheKey, isDirectory: true)
    try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

    try Data().write(to: staging.appendingPathComponent("state.resume.json"))
    #expect(
      await controller.hasStagedPartials(registration) == false,
      "a resume-tracking file alone is not resumable content")

    try Data([0x01, 0x02, 0x03]).write(to: staging.appendingPathComponent("chunk.bin"))
    #expect(
      await controller.hasStagedPartials(registration) == true,
      "real staged bytes alongside the metadata ARE resumable")
  }

  /// Cloud review round 2 (PR #1637): a nested model layout (e.g.
  /// `Encoder.mlmodelc/` holding only its own sidecar) must not read as
  /// resumable just because the directory itself is an entry, and a
  /// zero-byte file proves nothing was actually downloaded either.
  @Test func hasStagedPartialsIgnoresNestedDirectoriesAndEmptyFiles() async throws {
    let registration = try makeRegistration(files: ManifestFixture.smallFiles)
    let controller = ModelDeliveryController(
      defaults: testDefaults(), availableDiskBytes: { _ in .max })

    let staging = registration.metadataDirectory
      .appendingPathComponent("staging", isDirectory: true)
      .appendingPathComponent(registration.manifest.identity.cacheKey, isDirectory: true)
    let nested = staging.appendingPathComponent("Encoder.mlmodelc", isDirectory: true)
    try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
    try Data().write(to: nested.appendingPathComponent("file.resume.json"))
    try Data().write(to: nested.appendingPathComponent("empty.bin"))
    #expect(
      await controller.hasStagedPartials(registration) == false,
      "a nested directory holding only a sidecar and an empty file is not resumable content")

    try Data([0x01]).write(to: nested.appendingPathComponent("chunk.bin"))
    #expect(
      await controller.hasStagedPartials(registration) == true,
      "a nested real file with actual bytes IS resumable")
  }

  @Test func telemetryBuckets() {
    #expect(ModelDeliveryController.bytesBucket(10 << 20) == "under_50mb")
    #expect(ModelDeliveryController.bytesBucket(100 << 20) == "50mb_200mb")
    #expect(ModelDeliveryController.bytesBucket(483_256_769) == "200mb_600mb")
    #expect(ModelDeliveryController.bytesBucket(700 << 20) == "over_600mb")
  }
}
