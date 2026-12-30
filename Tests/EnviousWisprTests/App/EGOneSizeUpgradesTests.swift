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
/// beside the older revision's record, so no network is used.
@MainActor
@Suite(
  "Every installed EG-1 size is upgraded, the size in use first (#4473)", .tags(.productOutcome))
struct EGOneSizeUpgradesTests {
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

  private final class Mac {
    let root = TestTemporaryDirectory.url.appendingPathComponent(
      "eg1-size-upgrades-\(UUID().uuidString)", isDirectory: true)
    let store: UserDefaults
    let settings: SettingsManager
    let controller: ModelDeliveryController
    let log = DeliveryLog()
    var installs: [EGOneSizeUpgrades.Install] = []
    var activated: [EGOneSize] = []
    var onActivate: (EGOneSize) -> Void = { _ in }

    @MainActor
    init(onboarding: OnboardingState = .completed) async throws {
      let suite = "eg1-size-upgrades-\(UUID().uuidString)"
      store = try #require(TestDefaults.suite(suite))
      controller = ModelDeliveryController(defaults: TestDefaults.suite(suite)!)
      settings = SettingsManager(defaults: store)
      settings.onboardingState = onboarding
      for size in EGOneSize.allCases {
        let registration = try EGOneArtifactCatalog.modelRegistration(
          size,
          manifest: EGOneMLXDeliveryTests.modelManifest(size, base: "https://unused.invalid/"),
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
        installs: installs, appSupportDirectory: root, settings: settings, defaults: store)
    }

    @MainActor
    func install(_ size: EGOneSize) throws -> EGOneSizeUpgrades.Install {
      try #require(installs.first { $0.size == size })
    }

    /// An older revision was admitted: its record, and a file the new revision does not have.
    @MainActor
    func putOlderRevision(_ sizes: EGOneSize...) throws {
      for size in sizes {
        let registration = try install(size).registration
        let files = EGOneMLXDeliveryTests.modelFiles.map { ($0.path, $0.content) }
        for (path, content) in files + [("older.safetensors", Data("older".utf8))] {
          let url = registration.installDirectory.appendingPathComponent(path)
          try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
          try content.write(to: url)
        }
        let current = registration.manifest.identity
        let older = ModelIdentity(
          family: current.family, name: current.name, revision: "rev-a", variant: current.variant,
          runtimeABI: current.runtimeABI)
        try FileManager.default.createDirectory(
          at: registration.metadataDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(
          CacheAdmission.AdmissionMarker(
            manifestDigest: "older", admittedAt: Date(timeIntervalSince1970: 1),
            files: [.init(path: "older.safetensors", sizeBytes: 5, mtime: 1)])
        ).write(
          to: registration.metadataDirectory.appendingPathComponent(
            "\(older.cacheKey).admission.json"))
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
}
