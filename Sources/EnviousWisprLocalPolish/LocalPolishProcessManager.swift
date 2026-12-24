import Darwin
import EnviousWisprCore
import Foundation
import os

/// Endpoint of a ready local inference server: where to send requests and
/// the per-launch bearer token that authenticates the app to it.
///
/// #4493: `socketPath` is the private socket of that one launch (in its own mode-0700 folder);
/// no network port exists.
public struct LocalPolishEndpoint: Sendable, Equatable {
  public let socketPath: String
  public let authToken: String
  /// Context window the server was launched with — the polish step's
  /// input-size preflight reads this so an over-budget dictation skips
  /// whole (silent raw fallback), never truncates silently.
  public let contextTokens: Int
  public let hasLearnedWordAdapter: Bool
  /// Where the helper exchange connects, with the bearer it sends.
  public var address: LocalPolishHelperAddress {
    LocalPolishHelperAddress(socketPath: socketPath, authToken: authToken)
  }

  public init(
    socketPath: String, authToken: String, contextTokens: Int,
    hasLearnedWordAdapter: Bool = false
  ) {
    self.socketPath = socketPath
    self.authToken = authToken
    self.contextTokens = contextTokens
    self.hasLearnedWordAdapter = hasLearnedWordAdapter
  }
}

/// Health of the EG-1 limb as shown in settings. ADVISORY DISPLAY ONLY —
/// the pipeline never reads it (the polish call at dictation time is the
/// truth; a stale green can never mask a dead server).
public enum EGOneHealth: Sendable, Equatable {
  case green
  case yellow(reason: String)
  case red(reason: String)
}

/// Spawns, monitors, and terminates the local polish inference server (#1271).
///
/// Single authority for server RUNTIME (process lifecycle + health).
/// Distribution (download/verify/admit) is the shared
/// `EnviousWisprModelDelivery` engine's concern, reached via
/// `EGOneDeliveryAdapter` (#1348 Phase 3, formerly `EGOneModelStore`).
///
/// Heart & Limbs: this whole subsystem is a limb. The server is a separate
/// process (a crash can never take the app down), it is terminated under
/// critical memory pressure (it may never starve heart-path ASR — the
/// #286/#295 Ollama dual-residency incident is the precedent), and every
/// failure surfaces to dictation as a silent raw-text fallback.
public actor LocalPolishProcessManager {
  /// Closed startup diagnosis for the checker. Polish can continue after this.
  public enum CheckerFailureReason: String, Sendable, Equatable {
    case adapterMissing = "adapter_missing"
    case adapterServerExited = "adapter_server_exited"
    case adapterServerNeverReady = "adapter_server_never_ready"
  }

  public enum ServerState: Sendable, Equatable {
    case stopped
    case starting
    case ready(LocalPolishEndpoint)
    /// Terminated by the memory-pressure source. A later take starts it again when memory
    /// reads normal (`LocalPolishRuntime.loadForTake`, #5537); so do settings and launch.
    case pausedForMemoryPressure
    /// Spawn or crash-restart failed twice this session.
    case failed(reason: String)
    /// #3988: a READY server was stopped from outside the app (clean exit or a
    /// stop signal). Idle, not a failure: no automatic restart and no crash
    /// budget spent; the next explicit activation starts it.
    case stoppedOutside
  }

  /// #3988: state and the outstanding outside stop, read and published as ONE
  /// value. The stop's identity cannot live in the state alone: recovery moves
  /// the state to `.starting` at once, and a dictation that misses polish
  /// during that start must still name the stop it missed because of.
  public struct Lifecycle: Sendable, Equatable {
    public let state: ServerState
    /// Launch generation of the child stopped from outside, outstanding until
    /// the server is ready again or deliberately stopped. A failed recovery
    /// keeps it for diagnosis; `state` says the recovery failed.
    public let outsideStopGeneration: Int?

    public init(state: ServerState, outsideStopGeneration: Int? = nil) {
      self.state = state
      self.outsideStopGeneration = outsideStopGeneration
    }

    public static let stopped = Lifecycle(state: .stopped)
  }

  /// What a polish attempt meets, read in ONE manager turn (#3988), so the
  /// endpoint and the stop evidence cannot describe two different moments.
  public struct Availability: Sendable, Equatable {
    public let endpoint: LocalPolishEndpoint?
    /// The outside stop that leaves no endpoint, when that is why.
    public let outstandingOutsideStop: Int?
    /// The outside stop whose recovery take is the asking take: the first live
    /// take to meet that stop, still outstanding or replaced by the ready
    /// server. The same take asking again gets it again; any other take, and
    /// any request without a take, gets nil.
    public let recoveryOutsideStop: Int?
    /// #5646: the app's own critical-memory pause that leaves no endpoint, when that is why.
    public let outstandingMemoryPause: Int?

    public static let unavailable = Availability(
      endpoint: nil, outstandingOutsideStop: nil, recoveryOutsideStop: nil,
      outstandingMemoryPause: nil)
  }

  /// #3988: how an accepted termination is handled. Closed allowlist: only an
  /// unexpected exit of a READY server with exit status 0 or a stop signal
  /// (SIGHUP, SIGINT, SIGKILL, SIGTERM) is an outside stop. Everything else,
  /// including any value this list does not name, keeps today's crash policy.
  /// "Crash policy" names the handling, not a proven crash.
  enum TerminationClass: Sendable, Equatable {
    case outsideStop
    case crashPolicy
  }

  /// The one classification. Lifecycle and telemetry both read it from the same
  /// accepted record, so they cannot disagree about one exit.
  static func classify(_ record: ChildProcessFailure) -> TerminationClass {
    guard record.role == .server, record.phase == .ready,
      let termination = record.termination, let status = record.status
    else { return .crashPolicy }
    return classifyTermination(termination, status: status)
  }

  private static func classifyTermination(
    _ termination: ChildProcessFailure.Termination, status: Int32
  ) -> TerminationClass {
    switch termination {
    case .exit: return status == 0 ? .outsideStop : .crashPolicy
    case .signal:
      return [SIGHUP, SIGINT, SIGKILL, SIGTERM].contains(status) ? .outsideStop : .crashPolicy
    }
  }

  /// Filesystem + process seams, injectable so lifecycle tests can run a
  /// fake server binary (plan §11: spawn/crash/restart-once/port-conflict/
  /// memory-pressure tests without a 2.7 GB model).
  public struct Configuration: Sendable {
    /// What to launch (#4473). The stable launch inputs live here once; this wrapper adds only
    /// how to execute them.
    public var spec: LocalPolishLaunchSpec
    /// Seconds to wait for the HTTP surface after spawn (model load takes
    /// seconds on a real machine). Tests shrink this so a fake server that
    /// never binds fails fast instead of stalling the suite.
    public var readinessBudgetSeconds: Int
    /// Captured by the coordinator at launch, never inferred from a later selection.
    public var owningProvider: LLMProvider?
    /// The exact model the process is launched for (#4473): the identity availability and
    /// failures are handed out under. Set by the coordinator with `owningProvider`.
    public var owningModel: LocalPolishModelID?
    /// Renders the child's launch from the spec being spawned and the private connection made
    /// for that spawn (#4473, #4493). Required, with no default: the process manager knows no
    /// engine's command line, so each engine supplies its own.
    public var makeLaunch:
      @Sendable (LocalPolishLaunchSpec, LocalPolishLaunchConnection.Inputs) ->
        LocalPolishLaunchCommand
    /// Where this manager's launch folders live (#4493). The app never changes it.
    var launchHome: LocalPolishLaunchHome = .userCache
    /// The queue the launch folder's watch registers on (#4493); nil is the connection's own.
    /// Tests park registration with an inactive queue.
    var watchQueue: DispatchQueue?
    /// The pause between readiness requests. The app keeps 500 ms; a test launch home (a fake
    /// helper that answers within milliseconds) polls every 20 ms, so each fake start does not
    /// sit out a whole pause.
    var readinessPollInterval: Duration = .milliseconds(500)
    #if DEBUG
      var onReadinessPollForTesting: (@Sendable (Int32) -> Void)?
    #endif

    public init(
      spec: LocalPolishLaunchSpec,
      makeLaunch: @escaping @Sendable (LocalPolishLaunchSpec, LocalPolishLaunchConnection.Inputs)
        -> LocalPolishLaunchCommand,
      readinessBudgetSeconds: Int = 60, owningProvider: LLMProvider? = nil
    ) {
      self.spec = spec
      self.readinessBudgetSeconds = readinessBudgetSeconds
      self.owningProvider = owningProvider
      self.makeLaunch = makeLaunch
    }

    /// The same configuration with its launch folders in `home` and 20 ms readiness polling
    /// (tests; the app keeps `.userCache` and 500 ms).
    // periphery:ignore - test seam: tests put their launches in the test folder
    func inLaunchHome(_ home: LocalPolishLaunchHome) -> Configuration {
      var copy = self
      copy.launchHome = home
      copy.readinessPollInterval = .milliseconds(20)
      return copy
    }

    /// The execution copy for a bare-base fallback: the same controls, the spec without its
    /// adapter. The caller's requested configuration is not changed.
    func withoutLearnedWordAdapter() -> Configuration {
      var fallback = self
      fallback.spec = spec.withoutLearnedWordAdapter()
      return fallback
    }
  }

  private(set) var state: ServerState = .stopped
  /// The one authority for the outstanding outside stop (#3988). Set only by
  /// `handleTermination`, cleared only by `transition(to: .ready)` and by the
  /// deliberate stops (`stop()`, memory-pressure pause).
  private var outsideStopGeneration: Int?
  /// #5646: launch generation of the child the app paused for critical memory. Set only by
  /// `pauseForMemoryPressure`, cleared only by `transition(to: .ready)` and `stop()`, so a take
  /// that meets the comeback still starting inherits the cause.
  private var memoryPauseGeneration: Int?
  var lifecycle: Lifecycle { Lifecycle(state: state, outsideStopGeneration: outsideStopGeneration) }
  /// Bumped on every transition (#3988), so each published lifecycle carries
  /// its place in emission order before any hop can reorder it.
  private var revision = 0
  /// The outside stop the current ready server replaced (#3988); set when a
  /// recovery reaches ready, cleared by any other ready and by deliberate stops.
  private var recoveredOutsideStopGeneration: Int?
  /// The stop most recently attributed, and the live take it belongs to (#3988).
  private var recoveryTake: (generation: Int, takeID: String)?
  /// The engine the current process was launched for (#3988). Evidence and
  /// attribution are handed only to that engine, checked here at the authority.
  private var owner: LocalPolishModelID?
  public private(set) var checkerFailureReason: CheckerFailureReason?
  /// Monotonic spawn token (#1271 matrix gap 1): `stop()` / memory-pressure
  /// pause / a newer spawn bump it, so a spawn whose readiness await resumes
  /// AFTER its generation ended can neither tear down a successor's process
  /// nor promote/fail over the successor's `.starting` state. (Same race
  /// shape as the crash-restart guard — this covers the normal start path.)
  private var launchGeneration = 0
  /// #4493: everything one running launch owns, held in ONE place: its generation, its
  /// configuration, the child, the child's observation and the private connection (folder,
  /// pipe, key file, watch). Set only after the child started; cleared, and its connection
  /// released, by `tearDownProcess()` or `releaseLaunch()`.
  private struct LaunchRecord {
    let generation: Int
    let configuration: Configuration
    let process: Process
    let observation: ChildProcessObservation
    let connection: LocalPolishLaunchConnection
  }
  private var launch: LaunchRecord? {
    didSet {
      let child = launch.map { ($0.process, $0.observation, $0.configuration.spec.modelID) }
      ownedChild.withLock { $0 = child }
    }
  }
  private var process: Process? { launch?.process }
  private var processObservation: ChildProcessObservation? { launch?.observation }
  /// #4493: the first spawn of this manager removes launch folders that earlier app processes
  /// left behind.
  private var leftoversRemoved = false
  private var restartedOnceThisGeneration = false
  private var memoryPressureSource: (any DispatchSourceMemoryPressure)?
  private var onStateChange: (@Sendable (LocalPolishLifecycleEvent) -> Void)?
  private var onProcessFailure: (@Sendable (ChildProcessFailure) -> Void)?
  /// One snapshot for synchronous readers: app quit must stop the exact child, and Settings
  /// attributes that child's physical footprint to the model it was launched with.
  private let ownedChild = OSAllocatedUnfairLock<
    (process: Process, observation: ChildProcessObservation, model: LocalPolishModelID)?
  >(initialState: nil)

  nonisolated func modelFootprint() -> (model: LocalPolishModelID, bytes: UInt64)? {
    guard let child = ownedChild.withLock({ $0 }), child.process.isRunning else { return nil }
    var task: mach_port_name_t = 0
    guard task_name_for_pid(mach_task_self_, child.process.processIdentifier, &task) == KERN_SUCCESS
    else { return nil }
    defer { mach_port_deallocate(mach_task_self_, task) }
    var usage = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: usage) / MemoryLayout<integer_t>.size)
    let status = withUnsafeMutablePointer(to: &usage) { pointer in
      pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(task, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    guard status == KERN_SUCCESS, child.process.isRunning else { return nil }
    // Footprint includes Metal allocations that RSS misses. Compressed pages are charged
    // at their original size; leave them out of the estimate of RAM released by a switch.
    return (child.model, usage.phys_footprint - min(usage.phys_footprint, usage.compressed))
  }

  public init() {}

  #if DEBUG
    public struct QualificationChildSignal: Sendable, Equatable {
      public let pid: Int32
      public let generation: Int
      public let role: String

      public init(pid: Int32, generation: Int) {
        self.pid = pid
        self.generation = generation
        self.role = "local_polish_server"
      }
    }

    /// Signal accepted is not proof of termination; the runtime driver verifies the exit.
    public func qualificationTrapOwnedReadyChild() -> QualificationChildSignal? {
      guard ProcessInfo.processInfo.environment["EW_FAULT_INJECTION"] == "1",
        case .ready = state,
        let proc = process, proc.isRunning
      else { return nil }
      let generation = launchGeneration
      let pid = proc.processIdentifier
      guard pid > 0, pid != getpid(), process === proc,
        generation == launchGeneration, proc.isRunning, proc.processIdentifier == pid
      else { return nil }
      guard Darwin.kill(pid, SIGTRAP) == 0 else { return nil }
      return QualificationChildSignal(pid: pid, generation: generation)
    }
  #endif

  /// #2649: read the current state without registering, so the coordinator can
  /// seed a per-model observer without disturbing the single manager observer.
  public func currentLifecycle() -> Lifecycle { lifecycle }
  /// The lifecycle and its revision, read in one turn.
  public func currentEvent() -> LocalPolishLifecycleEvent {
    LocalPolishLifecycleEvent(lifecycle: lifecycle, order: revision)
  }

  public func setStateObserver(_ observer: @escaping @Sendable (LocalPolishLifecycleEvent) -> Void) {
    onStateChange = observer
    observer(currentEvent())
  }

  public func setProcessFailureObserver(
    _ observer: @escaping @Sendable (ChildProcessFailure) -> Void
  ) {
    onProcessFailure = observer
  }

  private func transition(to newState: ServerState) {
    state = newState
    switch newState {
    case .starting: processObservation?.publish(.starting)
    case .ready:
      processObservation?.publish(.ready)
      recoveredOutsideStopGeneration = outsideStopGeneration
      outsideStopGeneration = nil
      memoryPauseGeneration = nil
    case .stopped, .pausedForMemoryPressure, .failed, .stoppedOutside: break
    }
    revision += 1
    onStateChange?(currentEvent())
  }

  /// Current endpoint iff ready. Fast, never boots the server — dictation
  /// during boot silently falls back (never blocks paste).
  public func activeEndpoint() -> LocalPolishEndpoint? {
    if case .ready(let endpoint) = state { return endpoint }
    return nil
  }

  /// The endpoint and its outside-stop evidence for `provider`, from this one
  /// turn (#3988). Never boots or waits, like `activeEndpoint()`. Only a live
  /// take (`takeID`) can become a stop's recovery take; a file import, a
  /// replay or another engine reads without using it up.
  public func observeAvailability(
    for model: LocalPolishModelID, claimingFor takeID: String?
  ) -> Availability {
    guard owner == model else { return .unavailable }
    let endpoint = activeEndpoint()
    let met = endpoint == nil ? outsideStopGeneration : recoveredOutsideStopGeneration
    var recovery: Int?
    if let met, let takeID {
      if let held = recoveryTake, held.generation == met {
        recovery = held.takeID == takeID ? met : nil
      } else {
        recoveryTake = (met, takeID)
        recovery = met
      }
    }
    return Availability(
      endpoint: endpoint, outstandingOutsideStop: endpoint == nil ? outsideStopGeneration : nil,
      recoveryOutsideStop: recovery,
      outstandingMemoryPause: endpoint == nil ? memoryPauseGeneration : nil)
  }

  // MARK: - Lifecycle

  /// Start the server. Idempotent behind actor isolation: no-ops while
  /// starting or ready. Resets the restart-once latch (explicit user or
  /// launch activation = a fresh generation).
  public func start(configuration: Configuration) async {
    _ = await startAndReport(configuration: configuration)
  }

  typealias StartReport = (event: LocalPolishLifecycleEvent, checkerFailure: CheckerFailureReason?, repairable: Bool)

  /// One manager turn reports the live endpoint and checker together. Only a failure of the
  /// requested base launch can authorize repair, and only while its failure is still current.
  func startAndReport(configuration: Configuration) async -> StartReport {
    switch state {
    case .starting, .ready: return liveStartReport()
    case .stopped, .pausedForMemoryPressure, .failed, .stoppedOutside: break
    }
    restartedOnceThisGeneration = false
    checkerFailureReason = nil
    let failureOrder = OSAllocatedUnfairLock<Int?>(initialState: nil)
    await spawn(configuration: configuration) { rejected in
      if rejected, self.checkerFailureReason == nil {
        let order = self.currentEvent().order
        failureOrder.withLock { $0 = order }
      }
    }
    // A restart can finish while startup is suspended. Its serving endpoint and checker
    // supersede the old launch's readiness, never its authorization to recheck model bytes.
    let report = liveStartReport()
    let repairable = failureOrder.withLock { $0 == report.event.order }
    return (report.event, report.checkerFailure, repairable)
  }

  func liveStartReport() -> StartReport {
    (currentEvent(), checkerFailureReason, false)
  }

  /// Returns the exact event this stop published (#3988), so a caller that
  /// relays it cannot pair `.stopped` with a later transition's revision.
  @discardableResult
  public func stop() -> LocalPolishLifecycleEvent {
    launchGeneration += 1
    outsideStopGeneration = nil
    memoryPauseGeneration = nil
    recoveredOutsideStopGeneration = nil
    owner = nil
    tearDownProcess()
    transition(to: .stopped)
    return currentEvent()
  }

  /// Synchronous kill for `applicationWillTerminate` — actor state is left
  /// as-is (the app is exiting); the only job is not orphaning the child.
  public nonisolated func terminateImmediately() {
    ownedChild.withLock { owned in
      owned?.observation.suppressIntentionalStop()
      if let proc = owned?.process, proc.isRunning {
        proc.terminationHandler = nil
        proc.terminate()
      }
      owned = nil
    }
  }

  /// Kill any STALE server left by a crashed previous instance (a crash
  /// bypasses `applicationWillTerminate`, orphaning a multi-GB child).
  /// Exact-path match: only processes running OUR bundled binary die; runs
  /// BEFORE this generation's spawn so it can never hit our own child.
  static func killStaleServers(
    binaryPath: String, initiator: LLMProvider? = nil, generation: Int? = nil,
    report: (@Sendable (ChildProcessFailure) -> Void)? = nil
  ) {
    let sweep = Process()
    runOrphanSweep(
      sweep, binaryPath: binaryPath, initiator: initiator, generation: generation, report: report)
  }

  /// Separate facts from cleanup policy; failed observation never prevents a later server launch.
  static func runOrphanSweep(
    _ sweep: Process, binaryPath: String, initiator: LLMProvider?, generation: Int?,
    report: (@Sendable (ChildProcessFailure) -> Void)?,
    launch: (Process) throws -> Void = { try $0.run() }
  ) {
    sweep.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
    // pkill -f is an unanchored REGEX over the whole command line — escape
    // metacharacters and anchor to argv[0] so only processes actually
    // RUNNING this binary die, never one whose command line merely mentions
    // the path (e.g. codesign signing it mid-build) (#1271 seam review).
    let escaped = NSRegularExpression.escapedPattern(for: binaryPath)
    sweep.arguments = ["-f", "^\(escaped)( |$)"]
    sweep.standardOutput = FileHandle.nullDevice
    sweep.standardError = FileHandle.nullDevice
    do {
      try launch(sweep)
    } catch {
      report?(
        ChildProcessFailure(
          role: .sweep, provider: initiator, generation: generation, phase: .cleanup,
          launchErrorCode: (error as NSError).code))
      return  // Foundation cannot wait for a Process that never launched.
    }
    sweep.waitUntilExit()
    if let failure = orphanSweepFailure(
      reason: sweep.terminationReason, status: sweep.terminationStatus,
      pid: sweep.processIdentifier,
      initiator: initiator, generation: generation
    ) {
      report?(failure)
    }
  }

  static func orphanSweepFailure(
    reason: Process.TerminationReason, status: Int32, pid: Int32,
    initiator: LLMProvider?, generation: Int?
  ) -> ChildProcessFailure? {
    guard reason == .uncaughtSignal || ![0, 1].contains(status) else { return nil }
    return ChildProcessFailure(
      role: .sweep, provider: initiator, generation: generation, phase: .cleanup,
      termination: reason == .uncaughtSignal ? .signal : .exit, status: status, pid: pid)
  }

  /// Ordered orphan reap for paths where spawn will NOT run (EG-1 selected
  /// but model missing / manifest blocked, or EG-1 not selected at all).
  /// Actor-isolated AND idle-gated, so it can never kill a child this
  /// manager owns or is mid-starting — callable from anywhere without the
  /// sweep-vs-fresh-spawn ordering concerns of a detached pkill (#1271 r11;
  /// retires the r10 race class rather than patching another call site).
  func reapOrphansIfIdle(binaryPath: String, initiator: LLMProvider? = nil) {
    switch state {
    case .stopped, .failed, .pausedForMemoryPressure, .stoppedOutside:
      Self.killStaleServers(
        binaryPath: binaryPath, initiator: initiator, generation: launchGeneration,
        report: onProcessFailure)
    case .starting, .ready:
      break
    }
  }

  private func tearDownProcess() {
    memoryPressureSource?.cancel()
    memoryPressureSource = nil
    if let process {
      // A startup death can be observed here before Foundation delivers its callback.
      // Record it once before suppressing the deliberate teardown of a live child.
      if !process.isRunning { processObservation?.recordTermination(process) }
      processObservation?.suppressIntentionalStop()
      if process.isRunning {
        process.terminationHandler = nil
        process.terminate()
      }
    }
    // #4493: after the stop signal, so the helper gets SIGTERM first and end-of-file second.
    releaseLaunch()
  }

  /// Releases the stored launch's private connection (watch first, then the pipe, then its
  /// files and folder) and forgets the launch. Signals nothing.
  private func releaseLaunch() {
    launch?.connection.release()
    launch = nil
  }

  private func spawn(configuration: Configuration, resolved: ((Bool) -> Void)? = nil) async {
    launchGeneration += 1
    let generation = launchGeneration
    owner = configuration.owningModel
    transition(to: .starting)

    guard FileManager.default.fileExists(atPath: configuration.spec.serverBinaryURL.path) else {
      transition(to: .failed(reason: "server_binary_missing"))
      return
    }
    // A previous app instance that CRASHED (bypassing applicationWillTerminate)
    // may have orphaned its server; reap it before spawning ours.
    Self.killStaleServers(
      binaryPath: configuration.spec.serverBinaryURL.path, initiator: configuration.owningProvider,
      generation: generation, report: onProcessFailure)
    let spec = configuration.spec
    // EG-1's helper reports both a missing model folder and a bad flag as exit 64.
    // Check the model and draft locations here so only the missing data qualifies for repair.
    guard Self.startupLocationsPresent(spec) else {
      transition(to: .failed(reason: "model_missing"))
      resolved?(true)
      return
    }
    if let adapter = configuration.spec.learnedWordAdapterURL,
      !FileManager.default.fileExists(atPath: adapter.path)
    {
      checkerFailureReason = .adapterMissing
      await spawn(configuration: configuration.withoutLearnedWordAdapter(), resolved: resolved)
      return
    }

    // #4493: the launch's private connection, made here and nowhere else: after the binary,
    // model and adapter checks (nothing exists for them to release) and before the child.
    if !leftoversRemoved {
      leftoversRemoved = true
      configuration.launchHome.removeLeftovers()
    }
    let secret = UUID().uuidString + UUID().uuidString
    let connection: LocalPolishLaunchConnection
    do {
      connection = try configuration.launchHome.makeConnection(secret: secret)
    } catch {
      transition(to: .failed(reason: "socket_path_unusable"))
      await AppLogger.shared.log(
        "Local polish server has no usable private socket folder", level: .info, category: "LLM")
      return
    }
    let command = configuration.makeLaunch(configuration.spec, connection.inputs)
    if command.writesKeyFile {
      do {
        try connection.writeKeyFile()
      } catch {
        connection.release()
        transition(to: .failed(reason: "spawn_failed"))
        return
      }
    }

    let proc = Process()
    proc.executableURL = configuration.spec.serverBinaryURL
    proc.arguments = command.arguments
    if !command.environment.isEmpty {
      proc.environment = ProcessInfo.processInfo.environment.merging(command.environment) {
        _, added in added
      }
    }
    // The helper's standard input is the "app is alive" pipe: when the last writer closes (the
    // app releases it, quits or dies), the helper sees end-of-file and stops itself.
    proc.standardInput = connection.standardInput
    // The server's stdout/stderr are noise for us; route to null so the
    // pipe buffers can never fill and wedge the child.
    proc.standardOutput = FileHandle.nullDevice
    proc.standardError = FileHandle.nullDevice
    let observation = ChildProcessObservation(
      provider: configuration.owningProvider, modelID: configuration.owningModel,
      generation: generation, report: onProcessFailure)
    proc.terminationHandler = { [weak self] terminated in
      let record = observation.recordTermination(terminated)
      Task { [weak self] in
        await self?.handleTermination(
          record: record, configuration: configuration, generation: generation)
      }
    }

    do {
      try proc.run()
    } catch {
      connection.release()
      onProcessFailure?(
        ChildProcessFailure(
          role: .server, provider: configuration.owningProvider, generation: generation,
          phase: .starting, launchErrorCode: (error as NSError).code,
          modelID: configuration.owningModel))
      transition(to: .failed(reason: "spawn_failed"))
      await AppLogger.shared.log(
        "Local polish server spawn failed: \(error.localizedDescription)",
        level: .info, category: "LLM")
      return
    }
    // The child holds its own copy of the reading end; this one would keep the pipe open.
    connection.closeParentReadEnd()
    if launch != nil {
      // Every path into a spawn tears the previous launch down first; this only keeps a
      // missed path from leaving a connection without an owner.
      releaseLaunch()
    }
    launch = LaunchRecord(
      generation: generation, configuration: configuration, process: proc,
      observation: observation, connection: connection)
    installMemoryPressureSource()
    if let preamble = command.stdinPreamble {
      do {
        try connection.writePreamble(preamble)
      } catch {
        let repairable = Self.eligibleStartupFailure(proc, spec: spec)
        tearDownProcess()
        transition(to: .failed(reason: "spawn_failed"))
        resolved?(repairable)
        await AppLogger.shared.log(
          "Local polish server did not take its start-up input", level: .info, category: "LLM")
        return
      }
    }

    let endpoint = LocalPolishEndpoint(
      socketPath: connection.inputs.socketPath, authToken: secret,
      contextTokens: configuration.spec.contextTokens,
      hasLearnedWordAdapter: configuration.spec.learnedWordAdapterURL != nil)
    // Wait for the HTTP surface to come up (model load can take seconds;
    // poll /health until 200, the process dying, or budget exhausted).
    let healthy = await Self.awaitServerUp(
      endpoint: endpoint,
      budgetSeconds: configuration.readinessBudgetSeconds,
      pollInterval: configuration.readinessPollInterval,
      processIsAlive: { [weak proc] in
        let alive = proc?.isRunning == true
        #if DEBUG
          if let proc, alive { configuration.onReadinessPollForTesting?(proc.processIdentifier) }
        #endif
        return alive
      }
    )
    // A start/stop/start interleave leaves state `.starting` for the NEW
    // spawn when THIS spawn's await resumes — the `.starting` check alone
    // cannot distinguish generations, so a stale failure here would tear
    // down the successor's process (#1271 matrix gap 1).
    guard generation == launchGeneration else { return }
    guard healthy else {
      if configuration.spec.learnedWordAdapterURL != nil {
        checkerFailureReason = proc.isRunning ? .adapterServerNeverReady : .adapterServerExited
        tearDownProcess()
        await spawn(configuration: configuration.withoutLearnedWordAdapter(), resolved: resolved)
        return
      }
      // The termination handler may have already routed a startup death to
      // `.failed(crashed_during_start)`; do not overwrite its diagnosis.
      let repairable = Self.eligibleStartupFailure(proc, spec: spec)
      if case .starting = state {
        tearDownProcess()
        transition(to: .failed(reason: "server_never_became_ready"))
        resolved?(repairable)
      } else {
        releaseOwnLaunch(generation)
        if state == .failed(reason: "crashed_during_start") { resolved?(repairable) }
      }
      return
    }
    // A child can answer /health and exit before promotion. It never became
    // a ready process, so an adapter launch still needs the bare-base retry.
    guard case .starting = state, proc.isRunning else {
      await failBeforePromotion(
        configuration: configuration, generation: generation, process: proc, resolved: resolved)
      return
    }

    // #4493 §3.7: the launch folder is watched BEFORE ready is published, so a socket file
    // removed at any later moment is seen; one removed earlier is caught by the presence
    // check right after promotion.
    var watchFailed = false
    do {
      let onChange: @Sendable () -> Void = { [weak self] in
        Task { [weak self] in
          await self?.launchFolderChanged(generation: generation)
        }
      }
      if let queue = configuration.watchQueue {
        try await connection.startWatch(queue: queue, onChange: onChange)
      } else {
        try await connection.startWatch(onChange: onChange)
      }
    } catch {
      watchFailed = true
    }
    // A superseded launch touches nothing: whatever replaced it released this launch first.
    guard generation == launchGeneration else { return }
    // This launch's child died or its state changed while the watch was set up: its own exit.
    guard case .starting = state, proc.isRunning else {
      await failBeforePromotion(
        configuration: configuration, generation: generation, process: proc, resolved: resolved)
      return
    }
    if watchFailed {
      tearDownProcess()
      transition(to: .failed(reason: "spawn_failed"))
      await AppLogger.shared.log(
        "Local polish server folder could not be watched", level: .info, category: "LLM")
      return
    }
    transition(to: .ready(endpoint))
    // The helper read its key at start-up; the file is not needed while it runs.
    connection.removeKeyFile()
    if !connection.socketFilePresent {
      await launchFolderChanged(generation: generation)
      return
    }
    await AppLogger.shared.log(
      "Local polish server ready (private socket)", level: .info, category: "LLM")
  }

  /// The exit of a launch that answered health but is not promotable: its child died or the
  /// state moved on. An adapter launch takes the bare-base retry; any other releases its own
  /// launch and keeps whatever failure the termination handler publishes.
  private func failBeforePromotion(
    configuration: Configuration, generation: Int, process: Process, resolved: ((Bool) -> Void)?
  ) async {
    if configuration.spec.learnedWordAdapterURL != nil {
      checkerFailureReason = .adapterServerExited
      tearDownProcess()
      await spawn(configuration: configuration.withoutLearnedWordAdapter(), resolved: resolved)
      return
    }
    // Capture this child’s pre-promotion exit before releasing its launch.
    let startupDeath = state == .starting && launch?.generation == generation && launch?.process.isRunning == false
    releaseOwnLaunch(generation)
    if startupDeath { transition(to: .failed(reason: "crashed_during_start")) }
    if state == .failed(reason: "crashed_during_start") {
      resolved?(Self.eligibleStartupFailure(process, spec: configuration.spec))
    }
  }

  private static func startupLocationExists(_ url: URL, needsDirectory: Bool) -> Bool {
    var directory: ObjCBool = false
    return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory)
      && (!needsDirectory || directory.boolValue)
  }

  private static func startupLocationsPresent(_ spec: LocalPolishLaunchSpec) -> Bool {
    startupLocationExists(spec.modelURL, needsDirectory: spec.engineKind == .enviousDecode)
      && (spec.draftModelURL.map { startupLocationExists($0, needsDirectory: true) } ?? true)
  }

  /// Classify the requested base's startup failure while the child is still ours.
  /// A missing path can be observed before Foundation publishes the child's exit,
  /// including when the helper rejects its arguments before reading stdin.
  private static func eligibleStartupFailure(
    _ process: Process, spec: LocalPolishLaunchSpec
  ) -> Bool {
    if !startupLocationsPresent(spec) { return true }
    guard !process.isRunning else { return false }
    let termination: ChildProcessFailure.Termination =
      process.terminationReason == .uncaughtSignal ? .signal : .exit
    let status = process.terminationStatus
    if termination == .exit && status == 64 { return false }
    return classifyTermination(termination, status: status) == .crashPolicy
  }

  /// Real-boundary tests: closes only the current launch's pipe writer, as an app death would,
  /// and leaves the child, its watch and its folder to the manager. False without a launch.
  // periphery:ignore - test seam: R1/R2 real-boundary cases (EnviousDecodeEngineTests, LlamaServerRealBoundaryTests)
  func closeLaunchWriterForTesting() -> Bool {
    guard let launch else { return false }
    launch.connection.closeWriteEnd()
    return true
  }

  /// Real-boundary tests: the current launch's child, read only, so a test can observe how a
  /// deliberate stop ends it (that stop's own reporting stays suppressed).
  // periphery:ignore - test seam: LlamaServerRealBoundaryTests reads how a deliberate stop ends the child
  func launchProcessForTesting() -> Process? { launch?.process }

  /// Releases the stored launch only when it is this generation's.
  private func releaseOwnLaunch(_ generation: Int) {
    guard launch?.generation == generation else { return }
    tearDownProcess()
  }

  /// #4493 §3.7: the launch folder changed. Acts only when, at this moment, the launch is the
  /// current ready one and its socket file is gone: then no request can reach the helper,
  /// although it runs. The helper is stopped and started again once, through the restart a
  /// crashed ready helper takes; a second removal leaves local polish off.
  func launchFolderChanged(generation: Int) async {
    guard generation == launchGeneration, case .ready = state,
      let launch, launch.generation == generation, !launch.connection.socketFilePresent
    else { return }
    // A termination the observation already accepted wins: its own callback handles it,
    // including an outside stop and its notice.
    if launch.observation.claimIntentionalStop() != nil { return }
    // The launch's own configuration, read before the teardown below forgets the launch.
    let configuration = launch.configuration
    if restartedOnceThisGeneration {
      tearDownProcess()
      transition(to: .failed(reason: "socket_removed_twice"))
      await AppLogger.shared.log(
        "Local polish socket was removed again — staying down", level: .info, category: "LLM")
      return
    }
    restartedOnceThisGeneration = true
    tearDownProcess()
    transition(to: .starting)
    await AppLogger.shared.log(
      "Local polish socket was removed — restarting", level: .info, category: "LLM")
    // A stop, switch or newer launch during the await above owns the manager now; this
    // recovery must not start its own configuration over it.
    guard generation == launchGeneration, case .starting = state, process == nil else { return }
    await spawn(configuration: configuration)
  }

  private func handleTermination(
    record: ChildProcessFailure?, configuration: Configuration, generation: Int
  ) async {
    // A callback QUEUED for an old child can land after stop()+start()
    // moved this manager to a fresh generation — it must not nil the new
    // process, mark the new launch crashed, or trigger a rogue restart
    // (#1271 Codex r12; nulling the handler only covers teardowns WE
    // initiate, not an already-queued crash callback).
    guard generation == launchGeneration else { return }
    // Deliberate teardown paths null the handler first; reaching here
    // means the child died underneath us.
    guard case .ready = state else {
      if case .starting = state {
        releaseOwnLaunch(generation)
        transition(to: .failed(reason: "crashed_during_start"))
      }
      return
    }
    // #4493: the dead launch's connection goes with it, before any restart makes a new one.
    releaseLaunch()
    // #3988: something outside the app stopped a working server (macOS under
    // memory pressure, Activity Monitor, a `kill`). Treating that as a crash
    // spent the restart, and a second stop gave up for the session with polish
    // silently off. Stay idle instead; the next explicit activation starts it.
    // A missing record (an intentional stop suppressed before acceptance)
    // keeps today's handling.
    if let record, Self.classify(record) == .outsideStop {
      tearDownProcess()
      outsideStopGeneration = generation
      transition(to: .stoppedOutside)
      await AppLogger.shared.log(
        "Local polish server stopped from outside (\(record.termination?.rawValue ?? "unknown") "
          + "\(record.status.map(String.init) ?? "unknown")) — idle until next activation",
        level: .info, category: "LLM")
      return
    }
    if restartedOnceThisGeneration {
      transition(to: .failed(reason: "crashed_twice"))
      await AppLogger.shared.log(
        "Local polish server crashed twice this session — staying down", level: .info,
        category: "LLM")
      return
    }
    restartedOnceThisGeneration = true
    // Go honest IMMEDIATELY: the child is dead, so `.ready` must not
    // survive the await below — `activeEndpoint()` would hand out a dead
    // endpoint and `start()` would no-op against a lie (#1271 seam review).
    transition(to: .starting)
    await AppLogger.shared.log(
      "Local polish server crashed — restarting once", level: .info, category: "LLM")
    // Actor reentrancy: `stop()` / memory-pressure pause / a fresh `start()`
    // may have run during the await above — only the crashed generation
    // (still `.starting`, no new process; this handler nulled `process`
    // before the await) may restart, or a deactivated provider gets its
    // multi-GB server resurrected (#1271 Codex r4). #4493: and only while no newer launch
    // generation exists, so a stale restart never starts its captured configuration over one.
    guard generation == launchGeneration, case .starting = state, process == nil else { return }
    await spawn(configuration: configuration)
  }

  /// The limb may never starve the heart: on CRITICAL memory pressure the
  /// server is terminated and the provider skips until a later take finds
  /// memory normal, the user acts in settings, or the next launch (#5537).
  private func installMemoryPressureSource() {
    memoryPressureSource?.cancel()
    let source = DispatchSource.makeMemoryPressureSource(eventMask: .critical)
    source.setEventHandler { [weak self] in
      Task { [weak self] in await self?.pauseForMemoryPressure() }
    }
    source.activate()
    memoryPressureSource = source
  }

  func pauseForMemoryPressure() async {
    // `.starting` is INCLUDED: model load is exactly when the child's
    // footprint ramps, so critical pressure mid-start must kill it too
    // (#1271 Codex r6). The in-flight spawn self-heals: awaitServerUp bails
    // when the process dies, and its resume is generation-gated.
    switch state {
    case .ready, .starting: break
    case .stopped, .pausedForMemoryPressure, .failed, .stoppedOutside: return
    }
    memoryPauseGeneration = launchGeneration
    launchGeneration += 1
    outsideStopGeneration = nil
    recoveredOutsideStopGeneration = nil
    tearDownProcess()
    transition(to: .pausedForMemoryPressure)
    await AppLogger.shared.log(
      "Local polish server paused: critical memory pressure", level: .info, category: "LLM")
  }

  // MARK: - Health probe

  /// Health of the process. Every state but `ready` answers from the state alone and never
  /// runs `operation`; a ready process is asked the question it was handed, on its own
  /// endpoint (#4473). The process manager knows no prompt and no connector: WHAT a healthy
  /// answer looks like belongs to the engine that supplied the operation.
  ///
  /// `operation` is REQUIRED and has no default, for the reason the probe's spec never had
  /// one: a defaulted argument leaves no token at the call site, so no sweep could find a
  /// caller probing as the wrong model.
  public func probeHealth(
    expecting expected: LocalPolishEndpoint? = nil, operation: LocalPolishHealthProbe
  ) async -> EGOneHealth {
    switch state {
    case .stopped:
      return .red(reason: "not_running")
    case .starting:
      return .yellow(reason: "starting")
    case .pausedForMemoryPressure:
      return .yellow(reason: "paused_for_memory")
    case .stoppedOutside:
      return .yellow(reason: "stopped_outside")
    case .failed(let reason):
      return .red(reason: reason)
    case .ready(let endpoint):
      guard expected == nil || expected == endpoint, !Task.isCancelled else {
        return .red(reason: "not_running")
      }
      return await operation(endpoint)
    }
  }

  enum ServingProbeAdmission: Sendable {
    case unavailable
    case recovering
    case draining(Task<EGOneHealth, Never>)
    case admitted(LocalPolishLifecycleEvent, Task<EGOneHealth, Never>)
  }

  private struct ServingProbe {
    let id: UUID
    let endpoint: LocalPolishEndpoint
    let selection: Int
    let epoch: Int?
    let downloadID: UUID?
    let event: LocalPolishLifecycleEvent
    let work: Task<EGOneHealth, Never>
  }
  private var servingProbe: ServingProbe?

  /// Bind inference to the actual helper. An equivalent refresh awaiting the same
  /// launch, uninterrupted selection, and admission epoch receives the existing check.
  func admitServingProbe(
    for model: LocalPolishModelID, selection: Int, epoch: Int?, downloadID: UUID? = nil,
    operation: @escaping LocalPolishHealthProbe
  ) -> ServingProbeAdmission {
    guard owner == model, !Task.isCancelled else { return .unavailable }
    if case .starting = state { return .recovering }
    guard case .ready(let endpoint) = state else { return .unavailable }
    if let servingProbe, servingProbe.endpoint == endpoint {
      guard servingProbe.selection == selection, servingProbe.epoch == epoch,
        servingProbe.downloadID == downloadID
      else {
        // Discard the old verdict, but let its inference drain on this helper.
        return .draining(servingProbe.work)
      }
      return .admitted(servingProbe.event, servingProbe.work)
    }
    let id = UUID()
    let event = currentEvent()
    let work = Task { [weak self] in
      let result = await operation(endpoint)
      await self?.endServingProbe(id)
      return result
    }
    servingProbe = ServingProbe(
      id: id, endpoint: endpoint, selection: selection, epoch: epoch, downloadID: downloadID,
      event: event, work: work)
    return .admitted(event, work)
  }

  private func endServingProbe(_ id: UUID) {
    if servingProbe?.id == id { servingProbe = nil }
  }

  // MARK: - Helpers

  static func awaitServerUp(
    endpoint: LocalPolishEndpoint, budgetSeconds: Int,
    pollInterval: Duration = .milliseconds(500),
    processIsAlive: @escaping @Sendable () -> Bool = { true }
  ) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(budgetSeconds)
    let request = LocalPolishHelperRequest(method: .get, path: "/health", timeout: .seconds(2))
    while ContinuousClock.now < deadline {
      // A dead child can never become healthy — bail immediately instead
      // of burning the whole budget (also keeps fake-binary tests fast).
      guard processIsAlive() else { return false }
      if let response = try? await LocalPolishHelperExchange.perform(request, endpoint),
        response.status == 200
      {
        return true
      }
      try? await Task.sleep(for: pollInterval)
    }
    return false
  }
}

#if DEBUG
  // MARK: - #4319: DEBUG slot observation (Live UAT evidence only)

  extension LocalPolishProcessManager {
    /// A read-only control request on this manager's own ready server. Takes no lease, no
    /// reservation and no admission epoch; starts, probes and stops nothing.
    ///
    /// #4473: the request and the answer's shape belong to the engine that supplies
    /// `operation`; the values it reports are in `LocalPolishSlotInspection.swift`. This
    /// method keeps what is the process's own: only a ready server is asked, on its endpoint
    /// and launch generation, and an answer about a server that was replaced meanwhile is
    /// never reported. `operation` is REQUIRED and has no default.
    ///
    /// Failure order, unchanged: a transport failure is `transportFailed` even when the
    /// server was also replaced while the request was out, so the throw is handled BEFORE
    /// the replacement check.
    public func observeSlotsForDebug(
      operation: LocalPolishSlotInspection
    ) async -> EGOneSlotObservation {
      guard case .ready(let endpoint) = state else { return .unavailable }
      let generation = launchGeneration
      let observation: EGOneSlotObservation
      do {
        observation = try await operation(endpoint, generation)
      } catch {
        return .transportFailed
      }
      guard generation == launchGeneration, case .ready(let current) = state, current == endpoint
      else { return .replaced }
      return observation
    }
  }
#endif
