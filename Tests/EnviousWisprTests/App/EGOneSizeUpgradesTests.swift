import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprEG1Engine
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprLocalPolish
@testable import EnviousWisprModelDelivery

/// #4473: an app update that ships a new revision of Mini or Micro must reach the people who
/// have that size installed, as it always did for the full size.
///
/// When this fails, an updated app names a revision the Mac does not have, so polish on that
/// size stops until the user finds the size card and presses Finish upgrade. Rig: the real
/// controller, adapters and coordinators; the new revision's small files are already in place
/// beside the older revision's record, or served by the delivery suites' URL stub, which refuses
/// the connection until a test serves a size. No public address and no real wait is used.
@MainActor
@Suite(
  "Every installed EG-1 size is upgraded, the size in use first (#4473)", .tags(.productOutcome))
struct EGOneSizeUpgradesTests {
  init() {
    ChunkAppendDelegate.protocolClassesForTesting = [DeliveryStubProtocol.self]
  }

  /// Each size's first attempt and its admission, in the order the controller published them.
  private final class DeliveryLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []
    var lines: [String] { lock.withLock { recorded } }
    func record(_ family: ModelFamily, _ state: DeliveryState) {
      let step: String
      switch state {
      case .preparing: step = "started"
      case .admitted: step = "admitted"
      default: return
      }
      let line = "\(family.rawValue) \(step)"
      lock.withLock { if !recorded.contains(line) { recorded.append(line) } }
    }
  }

  /// The waits between retries. A test sees each one begin and ends it itself.
  @MainActor
  private final class RetryWaits {
    private var current: (length: Duration, timer: AsyncStream<Void>.Continuation)?
    private var watcher: BoundedTestSignal?

    func sleep(_ length: Duration) async throws {
      let (elapsed, timer) = AsyncStream.makeStream(of: Void.self)
      current = (length, timer)
      watcher?.fire()
      for await _ in elapsed {}
      try Task.checkCancellation()
    }

    /// The length of the wait that is running, or of the next one to begin; nil if none does.
    func next() async -> Duration? {
      if current == nil {
        let begun = BoundedTestSignal()
        watcher = begun
        _ = await begun.wait()
      }
      return current?.length
    }

    func end() {
      let timer = current?.timer
      current = nil
      timer?.finish()
    }
  }

  private final class FreeDisk: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes = Int64.max
    func set(_ value: Int64) { lock.withLock { bytes = value } }
    var value: Int64 { lock.withLock { bytes } }
  }

  private final class Mac {
    let root = TestTemporaryDirectory.url.appendingPathComponent(
      "eg1-size-upgrades-\(UUID().uuidString)", isDirectory: true)
    let store: UserDefaults
    let settings: SettingsManager
    let controller: ModelDeliveryController
    let log = DeliveryLog()
    let freeDisk = FreeDisk()
    let scope = "/eg1-size-upgrades-\(UUID().uuidString)/"
    let retryWaits: RetryWaits
    var installs: [EGOneSizeUpgrades.Install] = []
    var activated: [EGOneSize] = []
    var onActivate: (EGOneSize) -> Void = { _ in }

    @MainActor
    init(onboarding: OnboardingState = .completed) async throws {
      retryWaits = RetryWaits()
      let suite = "eg1-size-upgrades-\(UUID().uuidString)"
      store = try #require(TestDefaults.suite(suite))
      controller = ModelDeliveryController(
        defaults: TestDefaults.suite(suite)!,
        availableDiskBytes: { [freeDisk] _ in freeDisk.value })
      settings = SettingsManager(defaults: store)
      settings.onboardingState = onboarding
      DeliveryStubProtocol.beginScope(pathPrefix: scope)
      await controller.setBackoffSleepForTesting { _ in }
      for size in EGOneSize.allCases {
        let registration = try EGOneArtifactCatalog.modelRegistration(
          size,
          manifest: EGOneMLXDeliveryTests.modelManifest(size, base: base(size)),
          appSupport: root)
        installs.append(
          .init(
            size: size, registration: registration,
            adapter: EGOneDeliveryAdapter(
              controller: controller, registration: registration, version: nil, defaults: store),
            activate: { [weak self] in
              self?.activated.append(size)
              self?.onActivate(size)
            }))
      }
      await controller.addStateObserver { [log] in log.record($0.family, $1) }
    }

    /// The upgrades one app launch builds; a second call is the next launch.
    @MainActor
    func launch() -> EGOneSizeUpgrades {
      EGOneSizeUpgrades(
        installs: installs, appSupportDirectory: root, settings: settings, defaults: store,
        sleep: { [retryWaits] in try await retryWaits.sleep($0) })
    }

    private func base(_ size: EGOneSize) -> String {
      "https://mirror.invalid.example\(scope)\(size.rawValue)/"
    }

    /// From now on this size's files can be downloaded, once. `config` holds its first file back.
    func serve(_ size: EGOneSize, config gate: StubGate? = nil) {
      for (path, body) in [
        ("config.json", EGOneMLXDeliveryTests.config),
        ("model-00001-of-00002.safetensors.part1", EGOneMLXDeliveryTests.parts[0]),
        ("model-00001-of-00002.safetensors.part2", EGOneMLXDeliveryTests.parts[1]),
        ("model-00002-of-00002.safetensors", EGOneMLXDeliveryTests.shardTwo),
        ("helper/config.json", EGOneMLXDeliveryTests.draftConfig),
        ("helper/model.safetensors", EGOneMLXDeliveryTests.draftWeights),
      ] {
        DeliveryStubProtocol.enqueue(
          url: base(size) + path,
          .init(
            status: 200, headers: ["Content-Length": String(body.count)], body: body,
            gate: path == "config.json" ? gate : nil))
      }
    }

    func requests(_ size: EGOneSize) -> Int {
      DeliveryStubProtocol.requests(in: scope).filter { $0.contains(base(size)) }.count
    }

    @MainActor
    func install(_ size: EGOneSize) throws -> EGOneSizeUpgrades.Install {
      try #require(installs.first { $0.size == size })
    }

    /// An older revision was admitted: its record and its files. With the new files in place, one
    /// file the new revision does not have; otherwise the older version of every file.
    @MainActor
    func putOlderRevision(_ sizes: EGOneSize..., newFilesInPlace: Bool = true) throws {
      for size in sizes {
        let registration = try install(size).registration
        let older = Data("older".utf8)
        let recorded =
          newFilesInPlace ? ["older.safetensors"] : EGOneMLXDeliveryTests.modelFiles.map(\.path)
        let new = EGOneMLXDeliveryTests.modelFiles.map { ($0.path, $0.content) }
        for (path, content) in (newFilesInPlace ? new : []) + recorded.map({ ($0, older) }) {
          let url = registration.installDirectory.appendingPathComponent(path)
          try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
          try content.write(to: url)
        }
        let current = registration.manifest.identity
        let prior = ModelIdentity(
          family: current.family, name: current.name, revision: "rev-a", variant: current.variant,
          runtimeABI: current.runtimeABI)
        try FileManager.default.createDirectory(
          at: registration.metadataDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(
          CacheAdmission.AdmissionMarker(
            manifestDigest: "older", admittedAt: Date(timeIntervalSince1970: 1),
            files: recorded.map { .init(path: $0, sizeBytes: 5, mtime: 1) })
        ).write(
          to: registration.metadataDirectory.appendingPathComponent(
            "\(prior.cacheKey).admission.json"))
      }
    }

    @MainActor
    func admitted() async -> Set<EGOneSize> {
      var sizes: Set<EGOneSize> = []
      for install in installs where await controller.isAdmitted(install.registration) {
        sizes.insert(install.size)
      }
      return sizes
    }
  }

  private static func steps(_ sizes: [EGOneSize]) -> [String] {
    sizes.map { EGOneArtifactCatalog.model($0).family.rawValue }
      .flatMap { ["\($0) started", "\($0) admitted"] }
  }

  @Test(
    "at launch every installed size is upgraded, one at a time, the size in use first",
    arguments: [
      (EGOneSize.full, [EGOneSize.full, .mini, .micro]), (.mini, [.mini, .full, .micro]),
      (.micro, [.micro, .full, .mini]),
    ])
  func launchUpgradesEverySize(inUse: EGOneSize, order: [EGOneSize]) async throws {
    let mac = try await Mac()
    defer { try? FileManager.default.removeItem(at: mac.root) }
    try mac.putOlderRevision(.full, .mini, .micro)
    mac.settings.selectEGOneSize(inUse)

    await mac.launch().runLaunch()

    #expect(await mac.admitted() == Set(EGOneSize.allCases))
    #expect(mac.log.lines == Self.steps(order))
    #expect(mac.activated == order, "each size's own runtime is asked, after its files are in")
  }

  @Test("a size picked while another one downloads goes next")
  func theSizeInUseIsReadForEachTurn() async throws {
    let mac = try await Mac()
    defer { try? FileManager.default.removeItem(at: mac.root) }
    try mac.putOlderRevision(.full, .mini, .micro)
    mac.settings.selectEGOneSize(.full)
    mac.onActivate = { [settings = mac.settings] in
      if $0 == .full { settings.selectEGOneSize(.micro) }
    }

    await mac.launch().runLaunch()

    #expect(mac.log.lines == Self.steps([.full, .micro, .mini]))
  }

  @Test("Setup holds every size back, then completing it upgrades them without a relaunch")
  func setupHoldsEverySize() async throws {
    let mac = try await Mac(onboarding: .settingUp)
    defer { try? FileManager.default.removeItem(at: mac.root) }
    try mac.putOlderRevision(.full, .mini, .micro)
    let upgrades = mac.launch()
    await upgrades.runLaunch()
    #expect(mac.log.lines.isEmpty)

    mac.settings.onboardingState = .completed
    await upgrades.onboardingDidComplete()

    #expect(await mac.admitted() == Set(EGOneSize.allCases))
  }

  @Test("a size the user removed or never installed is not downloaded by an update")
  func absentSizesStayAbsent() async throws {
    let mac = try await Mac()
    defer { try? FileManager.default.removeItem(at: mac.root) }
    try mac.putOlderRevision(.full, .mini)  // Micro was never installed.
    _ = mac.launch()
    let mini = try mac.install(.mini)
    _ = await mini.adapter.remove()
    #expect(
      FileManager.default.fileExists(
        atPath: mini.registration.installDirectory.appendingPathComponent("older.safetensors").path),
      "precondition: an older file outlives Remove, so only the recorded refusal keeps Mini away")

    await mac.launch().runLaunch()

    #expect(mac.log.lines == Self.steps([.full]))
    #expect(await mac.admitted() == [.full])
  }

  // MARK: - A failed download is asked again

  @Test("sizes whose download was refused are finished when the network is back, no relaunch")
  func networkBackFinishesTheSwap() async throws {
    let mac = try await Mac()
    defer { try? FileManager.default.removeItem(at: mac.root) }
    try mac.putOlderRevision(.full, .mini, newFilesInPlace: false)
    mac.settings.selectEGOneSize(.mini)
    let upgrades = mac.launch()
    await upgrades.runLaunch()
    #expect(await mac.admitted().isEmpty, "precondition: the server refused both sizes")
    #expect(mac.requests(.full) > 0 && mac.requests(.mini) > 0)
    for size in [EGOneSize.full, .mini] {
      let folder = try mac.install(size).registration.installDirectory
      for file in EGOneMLXDeliveryTests.modelFiles {
        #expect(
          FileManager.default.fileExists(atPath: folder.appendingPathComponent(file.path).path)
            == false,
          "precondition: the first attempt deleted every older file")
      }
    }

    mac.activated = []
    mac.serve(.full)
    mac.serve(.mini)
    await upgrades.networkDidReturn()

    #expect(await mac.admitted() == [.full, .mini])
    #expect(mac.activated == [.mini, .full], "the size in use first, each runtime asked once")
  }

  @Test("a server that keeps refusing is asked after 1, 5 and 15 minutes, then every 30")
  func slowTimerFinishesTheSwap() async throws {
    let mac = try await Mac()
    defer { try? FileManager.default.removeItem(at: mac.root) }
    try mac.putOlderRevision(.mini, newFilesInPlace: false)
    let upgrades = mac.launch()
    await upgrades.runLaunch()

    var asked = 0
    for minutes in [1, 5, 15, 30, 30] {
      #expect(await mac.retryWaits.next() == .seconds(minutes * 60))
      #expect(mac.requests(.mini) > asked, "each wait follows a real attempt")
      asked = mac.requests(.mini)
      mac.retryWaits.end()
    }
    #expect(await mac.retryWaits.next() == .seconds(30 * 60))
    #expect(await mac.admitted().isEmpty)

    let finished = BoundedTestSignal()
    mac.onActivate = { if $0 == .mini { finished.fire() } }
    mac.serve(.mini)
    mac.retryWaits.end()

    #expect(await finished.wait())
    #expect(await mac.admitted() == [.mini])
  }

  @Test("a retry stopped by a full disk is left to the user, its reason untouched")
  func aFullDiskIsNotAskedAgain() async throws {
    let mac = try await Mac()
    defer { try? FileManager.default.removeItem(at: mac.root) }
    try mac.putOlderRevision(.mini, newFilesInPlace: false)
    let upgrades = mac.launch()
    await upgrades.runLaunch()
    let asked = mac.requests(.mini)
    mac.activated = []
    mac.serve(.mini)

    mac.freeDisk.set(0)
    await upgrades.networkDidReturn()
    #expect(mac.activated.isEmpty, "asking the runtime would replace the disk message")

    mac.freeDisk.set(.max)
    await upgrades.networkDidReturn()
    #expect(mac.requests(.mini) == asked)
  }

  enum Refusal: CaseIterable { case cancel, remove }

  @Test(
    "a size cancelled or removed while it waits is not asked again", arguments: Refusal.allCases)
  func refusalDuringTheWaitEndsTheRetry(_ refusal: Refusal) async throws {
    let mac = try await Mac()
    defer { try? FileManager.default.removeItem(at: mac.root) }
    try mac.putOlderRevision(.full, .mini, newFilesInPlace: false)
    let upgrades = mac.launch()
    await upgrades.runLaunch()
    let mini = try mac.install(.mini)

    switch refusal {
    case .cancel: await mini.adapter.cancel()
    case .remove: _ = await mini.adapter.remove()
    }
    let asked = mac.requests(.mini)
    mac.serve(.full)
    mac.serve(.mini)
    await upgrades.networkDidReturn()

    #expect(await mac.admitted() == [.full], "control: the size nobody refused is finished")
    #expect(mac.requests(.mini) == asked)
  }

  @Test("the network coming back while a pass runs starts no second one")
  func neverTwoPasses() async throws {
    let mac = try await Mac()
    defer { try? FileManager.default.removeItem(at: mac.root) }
    try mac.putOlderRevision(.full, .mini, newFilesInPlace: false)
    mac.settings.selectEGOneSize(.full)
    let gate = StubGate(parks: true)
    mac.serve(.mini, config: gate)
    let upgrades = mac.launch()
    let launch = Task { await upgrades.runLaunch() }
    // The full size was refused; Mini is downloading now.
    try #require(await gate.wait { !$0.parked.isEmpty })
    let asked = mac.requests(.full)
    mac.serve(.full)

    #expect(await BoundedTestSignal.awaitBounded { await upgrades.networkDidReturn() })

    #expect(mac.requests(.full) == asked, "the full size waits for the running pass to end")
    let parked = try #require(gate.snapshot.parked.first)
    gate.release(path: parked)
    await launch.value
    #expect(await mac.admitted() == [.mini])

    // Control: the full size was still owed, and the pass's own end arranged its retry.
    let finished = BoundedTestSignal()
    mac.onActivate = { if $0 == .full { finished.fire() } }
    #expect(await mac.retryWaits.next() == .seconds(60))
    mac.retryWaits.end()
    #expect(await finished.wait())
    #expect(await mac.admitted() == [.full, .mini])
  }

  @Test("Setup completing during the launch pass resumes the held size after that pass")
  func setupCompletingDuringLaunchTakesItsTurn() async throws {
    let mac = try await Mac(onboarding: .settingUp)
    defer { try? FileManager.default.removeItem(at: mac.root) }
    try mac.putOlderRevision(.full, .mini, .micro)
    mac.settings.selectEGOneSize(.full)
    let upgrades = mac.launch()
    var resumed: Task<Void, Never>?
    mac.onActivate = { [settings = mac.settings] _ in
      guard resumed == nil else { return }
      settings.onboardingState = .completed
      resumed = Task { await upgrades.onboardingDidComplete() }
    }

    await upgrades.runLaunch()
    await resumed?.value

    #expect(mac.log.lines == Self.steps([.mini, .micro, .full]))
  }
}
