import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import EnviousWisprServices
import Foundation
import Testing

@testable import EnviousWisprLLM
@testable import EnviousWisprLlamaEngine
@testable import EnviousWisprLocalPolish
@testable import EnviousWisprModelDelivery
@testable import EnviousWisprPipeline

@MainActor
@Suite(
  "A take brings a memory-paused polish server back (#5537)", .serialized, .tags(.productOutcome))
struct LocalPolishMemoryComebackTests {
  private typealias Recorder = EGOneRecordingRecoveryTests.AppliedRecorder

  private final class World {
    var pressure: OutsideStopContext.MemoryPressure? = .normal
    var instant = ContinuousClock.now
  }

  private struct Rig {
    let fixture: EGOneAdapterLifecycleTests.Fixture
    let runtime: LocalPolishRuntime
    let coordinator: LocalPolishServerCoordinator
    let world: World
    let cleanup: () -> Void
  }

  /// A running server for a selected EG-1 engine, then paused as a critical event pauses it.
  private func makePausedRig() async throws -> Rig {
    let fixture = try EGOneAdapterLifecycleTests.Fixture()
    let suite = "eg1-memory-comeback-\(UUID().uuidString)"
    let store = try #require(TestDefaults.suite(suite))
    let install = fixture.root.appendingPathComponent("base-install", isDirectory: true)
    let metadata = fixture.root.appendingPathComponent("metadata", isDirectory: true)
    try FileManager.default.createDirectory(at: install, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
    let registration = try EGOneDeliveryAdapterMappingTests.shardedFixtureRegistration(
      install: install, metadata: metadata)
    try Data(count: 1000).write(to: install.appendingPathComponent("eg-1-00001-of-00002.gguf"))
    try Data(count: 2000).write(to: install.appendingPathComponent("eg-1-00002-of-00002.gguf"))
    let delivery = EGOneDeliveryAdapter(
      controller: ModelDeliveryController(defaults: TestDefaults.suite(suite)!),
      registration: registration, version: nil, defaults: store)
    try #require(await delivery.adoptIfPresent(), "fixture model was not admitted")
    let manifest = EGOneManifest(
      modelName: LLMProvider.egOneModelName, version: "v2-sharded",
      contextTokens: 4096, promptTemplateID: "eg1-v1", minAppVersion: "0",
      downloadURL: URL(string: "https://example.invalid/eg1.gguf")!)
    let coordinator = LocalPolishServerCoordinator()
    let runtime = LocalPolishRuntime(
      manifest: manifest.runtimeFacts(expectedModelName: LLMProvider.egOneModelName),
      serverBinaryURL: fixture.binary, delivery: delivery,
      engine: fixture.engine(TestLocalPolishEngine()),
      defaults: store, coordinator: coordinator)
    let world = World()
    runtime.memoryPressureLevel = { world.pressure }
    runtime.currentInstant = { world.instant }
    runtime.isActiveProvider = { true }
    runtime.isSharedEngineBusy = { true }
    let rig = Rig(
      fixture: fixture, runtime: runtime, coordinator: coordinator, world: world,
      cleanup: {
        store.removePersistentDomain(forName: suite)
        fixture.cleanup()
      })
    let activation = try #require(runtime.activateAndProbe())
    await activation.value
    try await pause(rig)
    return rig
  }

  private func pause(_ rig: Rig) async throws {
    await rig.coordinator.pauseForMemoryPressureForTesting()
    try #require(await isPaused(rig), "the server did not pause")
  }

  private func isPaused(_ rig: Rig) async -> Bool {
    await rig.coordinator.lifecycle(for: .egOne(.full)).state == .pausedForMemoryPressure
  }

  private func launches(_ rig: Rig) throws -> Int { try rig.fixture.launches().count }

  @Test("memory must read normal now: then the take starts the server again")
  func startsOnlyAtNormal() async throws {
    let rig = try await makePausedRig()
    defer { rig.cleanup() }
    for level in [OutsideStopContext.MemoryPressure.warning, .critical, nil] {
      rig.world.pressure = level
      await rig.runtime.loadForTake()
      #expect(try launches(rig) == 1, "no load at \(String(describing: level))")
    }
    rig.world.pressure = .normal
    await rig.runtime.loadForTake()
    #expect(try launches(rig) == 2)
    #expect(await rig.runtime.activeEndpoint() != nil, "the take has a server to polish on")
  }

  @Test("a second pause inside 10 minutes of a comeback waits; a change of choice clears that")
  func spacing() async throws {
    let rig = try await makePausedRig()
    defer { rig.cleanup() }
    await rig.runtime.loadForTake()
    try await pause(rig)
    rig.world.instant += .seconds(599)
    await rig.runtime.loadForTake()
    #expect(try launches(rig) == 2)
    rig.world.instant += .seconds(1)
    await rig.runtime.loadForTake()
    #expect(try launches(rig) == 3)

    try await pause(rig)
    rig.runtime.deactivate()
    rig.runtime.isActiveProvider = { false }
    await rig.runtime.loadForTake()
    #expect(try launches(rig) == 3, "switched away: no load")
  }

  @Test("a removal waiting for this take is not cancelled by a comeback")
  func pendingRemovalStays() async throws {
    let rig = try await makePausedRig()
    defer { rig.cleanup() }
    rig.runtime.isPinnedInFlight = { true }
    #expect(rig.runtime.removeModel() == nil, "the take holds the engine, so the removal waits")
    rig.runtime.isActiveProvider = { false }
    await rig.runtime.loadForTake()
    #expect(try launches(rig) == 1)
    #expect(rig.runtime.isRemovalOutstanding)
  }

  @Test("an engine a job holds is skipped, queues no start and keeps the 10 minutes unused")
  func heldEngineIsSkipped() async throws {
    let rig = try await makePausedRig()
    defer { rig.cleanup() }
    guard case .granted(let lease) = await rig.runtime.acquireLocalServerResidency() else {
      Issue.record("the hold was refused")
      return
    }
    await rig.runtime.loadForTake()
    await rig.coordinator.releaseLease(lease)
    #expect(try launches(rig) == 1, "nothing was queued for the end of the job")
    await rig.runtime.loadForTake()
    #expect(try launches(rig) == 2)
  }

  @Test("the kernel value reads as normal, warning, critical or unknown")
  func kernelValue() {
    #expect(SystemMemoryPressure.level(kernelValue: 1) == .normal)
    #expect(SystemMemoryPressure.level(kernelValue: 2) == .warning)
    #expect(SystemMemoryPressure.level(kernelValue: 4) == .critical)
    #expect(SystemMemoryPressure.level(kernelValue: 0) == nil)
    #expect(SystemMemoryPressure.current() != nil, "the sysctl must be readable on a supported Mac")
  }
}
