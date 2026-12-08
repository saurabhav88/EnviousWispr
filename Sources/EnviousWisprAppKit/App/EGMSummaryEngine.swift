import EnviousWisprCore
import EnviousWisprLLM
import EnviousWisprLocalPolish
import EnviousWisprServices
import Foundation
import os

/// Owns the private `llama-server-egm` process for one EnviousMeet `EG-M` summary attempt.
///
/// Runs through a dedicated symlink (`Runtime/eg-m/llama-server-egm` -> bundled `llama-server`)
/// outside `Models/eg-m` so `CacheAdmission` never prunes it, and a private `ewlp` Unix socket +
/// `EW_STOP_ON_STDIN_EOF=1` pipe so `EG-M` never touches or evicts dictation's bundled
/// `envious-decode` or `S1-mini` (`llama-server`) helper, and exits cleanly as soon as the attempt
/// finishes.
@MainActor
final class EGMSummaryEngine {
  static let versionLabel = "EG-M V1.0"
  static let downloadSizeLabel = "6.5 GB"
  static let artifactRevision = "egm-1.1-g4-12b-biz-v2-s045-v53"
  nonisolated static let modelEntrypointFilename = "egm-base-00001-of-00024.gguf"
  nonisolated static let loraFilename = "egm-12b-biz-dpo-v2-lora.gguf"
  nonisolated static func contextTokens(physicalMemoryBytes: UInt64) -> Int {
    physicalMemoryBytes < 16 * 1_073_741_824 ? 16_384 : 49_152
  }
  nonisolated static var contextTokens: Int {
    contextTokens(physicalMemoryBytes: ProcessInfo.processInfo.physicalMemory)
  }
  static let outputReserveTokens = 2_304
  static let loraScale = 0.45
  static let callTimeoutSeconds: Double = 900

  static func formatVocabularyHint(_ words: [CustomWord]) -> String {
    let preferredCategories: Set<WordCategory> = [.brand, .person, .acronym, .domain]
    var seen: Set<String> = []
    var picked: [String] = []
    var charCount = 0
    for word in words {
      guard preferredCategories.contains(word.category) || word.source == .user else { continue }
      let canonical = word.canonical.trimmingCharacters(in: .whitespacesAndNewlines)
      guard canonical.count >= 2 else { continue }
      let key = canonical.lowercased()
      guard seen.insert(key).inserted else { continue }
      let added = picked.isEmpty ? canonical.count : canonical.count + 2
      if charCount + added > 280 || picked.count >= 35 { break }
      picked.append(canonical)
      charCount += added
    }
    return picked.joined(separator: ", ")
  }

  nonisolated static var defaultModelDirectory: URL {
    StorageRoot.live.dataDirectory.appendingPathComponent("Models/eg-m", isDirectory: true)
  }

  nonisolated static var serverSymlinkURL: URL {
    StorageRoot.live.dataDirectory
      .appendingPathComponent("Runtime/eg-m", isDirectory: true)
      .appendingPathComponent("llama-server-egm")
  }

  nonisolated static var bundledLlamaServerURL: URL? {
    guard let bundled = Bundle.main.url(forResource: "llama-server", withExtension: nil),
      FileManager.default.isExecutableFile(atPath: bundled.path)
    else { return nil }
    return bundled
  }

  nonisolated static func filesExist(in directory: URL) -> Bool {
    let fm = FileManager.default
    let modelPath = directory.appendingPathComponent(modelEntrypointFilename).path
    let loraPath = directory.appendingPathComponent(loraFilename).path
    return fm.fileExists(atPath: modelPath) && fm.fileExists(atPath: loraPath)
  }

  nonisolated static var isInstalled: Bool {
    bundledLlamaServerURL != nil && filesExist(in: defaultModelDirectory)
  }

  nonisolated static var installState: EGOneInstallState {
    isInstalled ? .installed(version: "1.0") : .notInstalled
  }

  private struct OwnedChild: @unchecked Sendable {
    let process: Process
    let connection: LocalPolishLaunchConnection
  }

  private struct WeakAttempt {
    weak var value: Attempt?
  }

  private(set) var isTerminating = false
  private let ownedChild = OSAllocatedUnfairLock<OwnedChild?>(initialState: nil)
  private var liveAttempts: [ObjectIdentifier: WeakAttempt] = [:]
  private var removalEpoch: UInt64 = 0
  private var activeRemovalCount = 0
  private var isRemoving: Bool { activeRemovalCount > 0 }
  private var activeBorrowCount = 0
  private var activeTeardowns: [ObjectIdentifier: Task<Bool, Never>] = [:]
  private var activeOrphanSweepTask: Task<Void, Never>?
  private var activeOrphanSweepToken: UInt64 = 0
  private var lingeringProcesses: [ObjectIdentifier: Process] = [:]
  private let send: LocalPolishHelperExchange.Perform
  private let customVocabulary: @MainActor () -> String
  private let modelDirectoryProvider: @MainActor () -> URL
  private let isAdmittedProvider: (@MainActor () -> Bool)?

  init(
    send: @escaping LocalPolishHelperExchange.Perform = LocalPolishHelperExchange.perform,
    customVocabulary: @escaping @MainActor () -> String = { "" },
    modelDirectory: @escaping @MainActor () -> URL = { EGMSummaryEngine.defaultModelDirectory },
    isAdmitted: (@MainActor () -> Bool)? = nil
  ) {
    self.send = send
    self.customVocabulary = customVocabulary
    self.modelDirectoryProvider = modelDirectory
    self.isAdmittedProvider = isAdmitted
  }

  var resolvedModelDirectory: URL { modelDirectoryProvider() }
  var resolvedModelURL: URL {
    resolvedModelDirectory.appendingPathComponent(Self.modelEntrypointFilename)
  }
  var resolvedLoraURL: URL { resolvedModelDirectory.appendingPathComponent(Self.loraFilename) }

  var isInstalled: Bool {
    guard Self.bundledLlamaServerURL != nil else { return false }
    if let isAdmittedProvider, !isAdmittedProvider() { return false }
    return Self.filesExist(in: resolvedModelDirectory)
  }

  private func pruneLiveAttempts() {
    liveAttempts = liveAttempts.filter { $0.value.value != nil }
  }

  func beginTermination() {
    isTerminating = true
    removalEpoch &+= 1
    pruneLiveAttempts()
    for entry in liveAttempts.values {
      entry.value?.markFinishedDuringTermination()
    }
    let child = ownedChild.withLock { current -> OwnedChild? in
      let taken = current
      current = nil
      return taken
    }
    if let child {
      child.connection.release()
      if child.process.isRunning {
        child.process.terminate()
      }
    }
  }

  /// Stops and awaits any running EG-M helper and teardown/sweep tasks before model removal deletes
  /// files on disk, without setting `isTerminating` so a subsequent re-download works in the same launch.
  func stopForRemoval() async -> Bool {
    activeRemovalCount += 1
    removalEpoch &+= 1
    defer { activeRemovalCount -= 1 }

    while true {
      pruneLiveAttempts()
      let currentAttempts = liveAttempts.values.compactMap(\.value)
      for attempt in currentAttempts {
        await attempt.finish()
      }
      if let child = clearOwnedChild() {
        await terminateAndAwaitExitTracking(child: child)
      }
      await awaitActiveTeardowns()
      if let sweep = activeOrphanSweepTask {
        await sweep.value
      }
      pruneLiveAttempts()
      let hasChild = ownedChild.withLock { $0 != nil }
      if liveAttempts.isEmpty && !hasChild && activeTeardowns.isEmpty
        && activeOrphanSweepTask == nil
      {
        break
      }
    }
    lingeringProcesses = lingeringProcesses.filter { $0.value.isRunning }
    if !lingeringProcesses.isEmpty {
      for proc in lingeringProcesses.values where proc.isRunning {
        kill(proc.processIdentifier, SIGKILL)
      }
      let retryDeadline = ContinuousClock.now + .seconds(1)
      while ContinuousClock.now < retryDeadline {
        lingeringProcesses = lingeringProcesses.filter { $0.value.isRunning }
        if lingeringProcesses.isEmpty { break }
        try? await Task.sleep(for: .milliseconds(50))
      }
      lingeringProcesses = lingeringProcesses.filter { $0.value.isRunning }
    }
    return lingeringProcesses.isEmpty
  }

  fileprivate func ensureNoLingeringHelpers() async throws {
    lingeringProcesses = lingeringProcesses.filter { $0.value.isRunning }
    guard !lingeringProcesses.isEmpty else { return }
    for proc in lingeringProcesses.values where proc.isRunning {
      kill(proc.processIdentifier, SIGKILL)
    }
    let deadline = ContinuousClock.now + .seconds(1)
    while ContinuousClock.now < deadline {
      lingeringProcesses = lingeringProcesses.filter { $0.value.isRunning }
      if lingeringProcesses.isEmpty { return }
      try? await Task.sleep(for: .milliseconds(50))
    }
    lingeringProcesses = lingeringProcesses.filter { $0.value.isRunning }
    if !lingeringProcesses.isEmpty {
      throw LLMError.requestFailed("Previous EG-M helper process has not exited yet")
    }
  }

  private func awaitActiveTeardowns() async {
    while let task = activeTeardowns.values.first {
      _ = await task.value
    }
  }

  private func terminateAndAwaitExitTracking(child: OwnedChild) async {
    let token = ObjectIdentifier(child.process)
    let task = Task {
      await Self.terminateAndAwaitExit(child: child)
    }
    activeTeardowns[token] = task
    let exited = await task.value
    activeTeardowns.removeValue(forKey: token)
    if !exited && child.process.isRunning {
      lingeringProcesses[token] = child.process
    } else {
      lingeringProcesses.removeValue(forKey: token)
    }
  }

  private func runOrphanSweep(binaryPath: String, requireIdle: Bool) async {
    while let existing = activeOrphanSweepTask {
      await existing.value
      if requireIdle { return }
    }
    lingeringProcesses = lingeringProcesses.filter { $0.value.isRunning }
    if requireIdle {
      pruneLiveAttempts()
      let hasChild = ownedChild.withLock { $0 != nil }
      guard !hasChild, liveAttempts.isEmpty, activeTeardowns.isEmpty,
        lingeringProcesses.isEmpty, activeBorrowCount == 0, !isTerminating, !isRemoving
      else { return }
    }
    // Detached utility task so the synchronous `pkill` + wait never blocks the main actor.
    activeOrphanSweepToken &+= 1
    let token = activeOrphanSweepToken
    let sweep = Task.detached(priority: .utility) {
      EGMSummaryEngine.reapOrphans(binaryPath: binaryPath)
    }
    activeOrphanSweepTask = sweep
    await sweep.value
    if activeOrphanSweepToken == token {
      activeOrphanSweepTask = nil
    }
  }

  /// Sweeps leftover `Runtime/eg-m/llama-server-egm` processes on launch when no attempt is active.
  func reapOrphansIfIdle() async {
    await runOrphanSweep(binaryPath: Self.serverSymlinkURL.path, requireIdle: true)
  }

  private nonisolated static func reapOrphans(binaryPath: String) {
    let escaped = NSRegularExpression.escapedPattern(for: binaryPath)
    let sweep = Process()
    sweep.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
    sweep.arguments = ["-f", "^\(escaped)( |$)"]
    sweep.standardOutput = FileHandle.nullDevice
    sweep.standardError = FileHandle.nullDevice
    do {
      try sweep.run()
      sweep.waitUntilExit()
    } catch {
      // Sweep failure should not block a clean launch attempt.
    }
  }

  func prepare() -> Result<MeetingSummaryProviders.Prepared, MeetingSummaryProviders.Unavailable> {
    pruneLiveAttempts()
    guard !isTerminating, !isRemoving, LLMProvider.isEGMSupported(), isInstalled else {
      return .failure(.notReady)
    }
    let attempt = Attempt(engine: self, removalEpoch: removalEpoch)
    liveAttempts[ObjectIdentifier(attempt)] = WeakAttempt(value: attempt)
    return .success(
      MeetingSummaryProviders.Prepared(
        execution: .local,
        window: MeetingSummary.Window(
          contextTokens: Self.contextTokens,
          outputReserveTokens: Self.outputReserveTokens,
          recovery: .highlights,
          usesEGMRecipe: true,
          customVocabularyHint: customVocabulary()),
        complete: { stage, messagesJSON in
          try await attempt.complete(stage: stage, messagesJSON: messagesJSON)
        },
        finish: { await attempt.finish() },
        borrow: { try await attempt.borrow() },
        artifactRevision: Self.artifactRevision,
        registerProgress: { sink in attempt.setProgressSink(sink) }))
  }

  private func clearOwnedChild(matching process: Process? = nil) -> OwnedChild? {
    ownedChild.withLock { state -> OwnedChild? in
      guard let current = state else { return nil }
      if let process, current.process !== process { return nil }
      state = nil
      return current
    }
  }

  private nonisolated static func terminateAndAwaitExit(child: OwnedChild) async -> Bool {
    child.connection.release()
    let proc = child.process
    guard proc.isRunning else { return true }
    proc.terminate()
    let deadline = ContinuousClock.now + .seconds(2)
    while proc.isRunning, ContinuousClock.now < deadline {
      try? await Task.sleep(for: .milliseconds(50))
    }
    if proc.isRunning {
      kill(proc.processIdentifier, SIGKILL)
      let killDeadline = ContinuousClock.now + .seconds(2)
      while proc.isRunning, ContinuousClock.now < killDeadline {
        try? await Task.sleep(for: .milliseconds(25))
      }
    }
    return !proc.isRunning
  }

  @MainActor
  final class Attempt {
    private weak var engine: EGMSummaryEngine?
    private let removalEpoch: UInt64
    private var endpoint: LocalPolishEndpoint?
    private var activeChild: OwnedChild?
    private var finished = false
    private let progressSink = OSAllocatedUnfairLock<(@Sendable (SummaryWriteProgress) -> Void)?>(
      initialState: nil)

    init(engine: EGMSummaryEngine, removalEpoch: UInt64) {
      self.engine = engine
      self.removalEpoch = removalEpoch
    }

    func markFinishedDuringTermination() {
      finished = true
    }

    private func ensureActive(engine: EGMSummaryEngine?) throws -> EGMSummaryEngine {
      try Task.checkCancellation()
      guard let engine, !engine.isTerminating, !engine.isRemoving, !finished,
        engine.removalEpoch == removalEpoch
      else {
        throw CancellationError()
      }
      return engine
    }

    nonisolated func setProgressSink(_ sink: @escaping @Sendable (SummaryWriteProgress) -> Void) {
      progressSink.withLock { $0 = sink }
    }

    nonisolated func emitProgress(_ progress: SummaryWriteProgress) {
      let sink = progressSink.withLock { $0 }
      sink?(progress)
    }

    func borrow() async throws -> MeetingSummaryProviders.BorrowOutcome {
      let engine = try ensureActive(engine: self.engine)
      if let existing = activeChild, existing.process.isRunning, endpoint != nil {
        return .ready
      }
      engine.activeBorrowCount += 1
      defer { engine.activeBorrowCount -= 1 }

      emitProgress(SummaryWriteProgress(stage: .startingEngine, fraction: 0.08))
      await teardownActiveChild()
      await engine.awaitActiveTeardowns()
      _ = try ensureActive(engine: self.engine)

      guard let bundled = EGMSummaryEngine.bundledLlamaServerURL else {
        throw LLMError.requestFailed("Bundled llama-server is missing for EG-M")
      }
      let modelPath = engine.resolvedModelURL.path
      let loraPath = engine.resolvedLoraURL.path
      guard !loraPath.contains(","), !loraPath.contains(":") else {
        throw LLMError.requestFailed("Invalid EG-M adapter path")
      }

      if let prior = engine.clearOwnedChild() {
        await engine.terminateAndAwaitExitTracking(child: prior)
        await engine.awaitActiveTeardowns()
      }
      try await engine.ensureNoLingeringHelpers()
      _ = try ensureActive(engine: self.engine)

      let symlinkURL = try ensureServerSymlink(to: bundled)
      await engine.runOrphanSweep(binaryPath: symlinkURL.path, requireIdle: false)
      _ = try ensureActive(engine: self.engine)

      let secret = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
      let connection = try LocalPolishLaunchConnection.create(secret: secret)
      do {
        try connection.writeKeyFile()
      } catch {
        connection.release()
        throw error
      }

      let proc = Process()
      proc.executableURL = symlinkURL
      proc.arguments = Self.launchArguments(
        modelPath: modelPath,
        loraPath: loraPath,
        inputs: connection.inputs)
      proc.standardInput = connection.standardInput
      proc.standardOutput = FileHandle.nullDevice
      proc.standardError = FileHandle.nullDevice
      var env = ProcessInfo.processInfo.environment
      env["EW_STOP_ON_STDIN_EOF"] = "1"
      proc.environment = env

      do {
        try proc.run()
        connection.closeParentReadEnd()
      } catch {
        connection.closeParentReadEnd()
        connection.release()
        throw error
      }

      let child = OwnedChild(process: proc, connection: connection)
      activeChild = child
      engine.ownedChild.withLock { $0 = child }

      let ep = LocalPolishEndpoint(
        socketPath: connection.inputs.socketPath,
        authToken: connection.inputs.secret,
        contextTokens: EGMSummaryEngine.contextTokens)

      do {
        try await waitForHealthy(process: proc, endpoint: ep, send: engine.send)
        connection.removeKeyFile()
        _ = try ensureActive(engine: self.engine)
        try await verifyLoRAAdapter(endpoint: ep, send: engine.send)
        _ = try ensureActive(engine: self.engine)
        endpoint = ep
        emitProgress(
          SummaryWriteProgress(
            stage: .readingTranscript(part: nil, totalParts: nil), fraction: 0.18))
        return .ready
      } catch {
        await teardownActiveChild()
        throw error
      }
    }

    func complete(stage: String, messagesJSON: String) async throws -> String {
      guard let engine, !engine.isTerminating, !finished, let endpoint else {
        throw LLMError.requestFailed("EG-M is not running")
      }
      guard let rawData = messagesJSON.data(using: .utf8),
        let messages = try JSONSerialization.jsonObject(with: rawData) as? [[String: Any]]
      else {
        throw MeetingSummary.Failure.providerFailed
      }

      let band = Self.progressBand(for: stage)
      let isAudit = stage == "pass2_audit"
      let initialStage: SummaryWriteProgress.Stage =
        isAudit
        ? .checkingDetails
        : (stage == "pass1_reduce"
          ? .writingSummary(part: nil, totalParts: nil)
          : .readingTranscript(part: band.part, totalParts: band.totalParts))
      emitProgress(SummaryWriteProgress(stage: initialStage, fraction: band.start))

      for attemptThink in [true, false] {
        _ = try ensureActive(engine: self.engine)
        let isMap = stage.hasPrefix("map")
        let maxTokens = isMap ? 1792 : (attemptThink ? 3072 : 2304)
        let payload: [String: Any] = [
          "messages": messages,
          "max_tokens": maxTokens,
          "temperature": 0,
          "stream": false,
          "chat_template_kwargs": ["enable_thinking": attemptThink],
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = LocalPolishHelperRequest(
          method: .post,
          path: "/v1/chat/completions",
          body: body,
          timeout: .seconds(EGMSummaryEngine.callTimeoutSeconds + 10))

        let pollSend = engine.send
        let pollEndpoint = endpoint
        let pollSink = progressSink.withLock { $0 }
        let pollTask = Task.detached(priority: .utility) {
          var pollTicks = 0
          while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(450))
            if Task.isCancelled { break }
            let slotReq = LocalPolishHelperRequest(
              method: .get, path: "/slots", timeout: .seconds(2))
            guard let slotResp = try? await pollSend(slotReq, pollEndpoint),
              slotResp.status == 200,
              let rows = try? JSONSerialization.jsonObject(with: slotResp.body) as? [[String: Any]],
              let first = rows.first
            else { continue }
            let processing = (first["is_processing"] as? Bool) ?? false
            let next = (first["next_token"] as? [[String: Any]])?.first
            let nDecoded = (next?["n_decoded"] as? Int) ?? 0
            pollTicks += 1
            let span = band.end - band.start
            if nDecoded > 0 {
              let genCurve = 1.0 - exp(-Double(nDecoded) / 360.0)
              let frac = band.start + span * (0.22 + 0.78 * genCurve)
              let activeStage: SummaryWriteProgress.Stage =
                isAudit
                ? .checkingDetails
                : .writingSummary(part: band.part, totalParts: band.totalParts)
              pollSink?(SummaryWriteProgress(stage: activeStage, fraction: frac))
            } else if processing {
              let prefillCurve = 1.0 - exp(-Double(pollTicks) / 8.0)
              let frac = band.start + span * (0.20 * prefillCurve)
              let prefillStage: SummaryWriteProgress.Stage =
                isAudit
                ? .checkingDetails
                : (stage == "pass1_reduce"
                  ? .writingSummary(part: nil, totalParts: nil)
                  : .readingTranscript(part: band.part, totalParts: band.totalParts))
              pollSink?(SummaryWriteProgress(stage: prefillStage, fraction: frac))
            }
          }
        }
        defer { pollTask.cancel() }

        let response: LocalPolishHelperResponse
        do {
          response = try await engine.send(request, endpoint)
        } catch LocalPolishHelperClientError.timedOut {
          throw MeetingSummary.Failure.timedOut
        } catch LocalPolishHelperClientError.notConnectable {
          throw URLError(.cannotConnectToHost)
        } catch LocalPolishHelperClientError.connectionLost {
          throw URLError(.networkConnectionLost)
        }

        if response.status != 200 {
          if response.status == 400, Self.isContextOverflow(response.body) {
            throw LLMError.classified(.inputTooLong)
          }
          throw LLMError.requestFailed("EG-M summary HTTP \(response.status)")
        }

        let json = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any]
        let choice = (json?["choices"] as? [[String: Any]])?.first
        if (choice?["finish_reason"] as? String)?.lowercased() == "length" {
          if attemptThink { continue }
          throw MeetingSummary.Failure.truncated
        }
        let rawContent = (choice?["message"] as? [String: Any])?["content"] as? String ?? ""
        let cleaned = EGMSummaryRecipe.stripInlineThink(rawContent)
        guard !cleaned.isEmpty else { throw MeetingSummary.Failure.empty }
        return cleaned
      }
      throw MeetingSummary.Failure.truncated
    }

    func finish() async {
      finished = true
      engine?.liveAttempts.removeValue(forKey: ObjectIdentifier(self))
      await teardownActiveChild()
      await engine?.awaitActiveTeardowns()
    }

    private func teardownActiveChild() async {
      endpoint = nil
      let child = activeChild
      activeChild = nil
      guard let child else { return }
      _ = engine?.clearOwnedChild(matching: child.process)
      if let engine {
        await engine.terminateAndAwaitExitTracking(child: child)
      } else {
        await EGMSummaryEngine.terminateAndAwaitExit(child: child)
      }
    }

    private func ensureServerSymlink(to target: URL) throws -> URL {
      let symlink = EGMSummaryEngine.serverSymlinkURL
      let binDir = symlink.deletingLastPathComponent()
      let fm = FileManager.default
      try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
      try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binDir.path)

      if let existingTarget = try? fm.destinationOfSymbolicLink(atPath: symlink.path) {
        if existingTarget == target.path { return symlink }
        try fm.removeItem(at: symlink)
      } else if fm.fileExists(atPath: symlink.path) {
        try fm.removeItem(at: symlink)
      }
      try fm.createSymbolicLink(atPath: symlink.path, withDestinationPath: target.path)
      return symlink
    }

    private static func launchArguments(
      modelPath: String, loraPath: String, inputs: LocalPolishLaunchConnection.Inputs
    ) -> [String] {
      [
        "-m", modelPath,
        "--host", inputs.socketPath,
        "-c", String(EGMSummaryEngine.contextTokens),
        "--api-key-file", inputs.keyFileURL.path,
        "-fa", "on",
        "--cache-type-k", "q8_0",
        "--cache-type-v", "q8_0",
        "--cache-ram", "0",
        "--cache-prompt",
        "--jinja",
        "-np", "1",
        "--repeat-penalty", "1.0",
        "--dry-multiplier", "0.8",
        "--dry-allowed-length", "4",
        "--dry-penalty-last-n", "256",
        "--reasoning", "on",
        "--reasoning-format", "deepseek",
        "--reasoning-budget", "256",
        "--lora-scaled", "\(loraPath):\(String(format: "%.4f", EGMSummaryEngine.loraScale))",
        "--sleep-idle-seconds", "120",
      ]
    }

    private struct ProgressBand: Sendable {
      let start: Double
      let end: Double
      let part: Int?
      let totalParts: Int?
    }

    private nonisolated static func progressBand(for stage: String) -> ProgressBand {
      if stage.hasPrefix("map:") {
        let parts = stage.dropFirst(4).split(separator: "/")
        if parts.count == 2, let idx = Int(parts[0]), let total = Int(parts[1]), total > 0 {
          let clamped = min(total, max(1, idx))
          let lo = 0.18 + 0.50 * Double(clamped - 1) / Double(total)
          let hi = 0.18 + 0.50 * Double(clamped) / Double(total)
          return ProgressBand(start: lo, end: hi, part: clamped, totalParts: total)
        }
        return ProgressBand(start: 0.20, end: 0.68, part: nil, totalParts: nil)
      }
      if stage == "pass1_reduce" {
        return ProgressBand(start: 0.70, end: 0.90, part: nil, totalParts: nil)
      }
      if stage == "pass2_audit" {
        return ProgressBand(start: 0.90, end: 0.97, part: nil, totalParts: nil)
      }
      return ProgressBand(start: 0.20, end: 0.90, part: nil, totalParts: nil)
    }

    private func waitForHealthy(
      process: Process, endpoint: LocalPolishEndpoint, send: LocalPolishHelperExchange.Perform
    ) async throws {
      let deadline = ContinuousClock.now + .seconds(120)
      while ContinuousClock.now < deadline {
        try Task.checkCancellation()
        if !process.isRunning {
          throw LLMError.requestFailed(
            "EG-M server exited during boot (\(process.terminationStatus))")
        }
        let req = LocalPolishHelperRequest(method: .get, path: "/health", timeout: .seconds(2))
        if let resp = try? await send(req, endpoint), resp.status == 200 {
          return
        }
        try await Task.sleep(for: .milliseconds(250))
      }
      throw MeetingSummary.Failure.timedOut
    }

    private func verifyLoRAAdapter(
      endpoint: LocalPolishEndpoint, send: LocalPolishHelperExchange.Perform
    ) async throws {
      let req = LocalPolishHelperRequest(
        method: .get, path: "/lora-adapters", timeout: .seconds(5))
      let resp = try await send(req, endpoint)
      guard resp.status == 200,
        let adapters = try? JSONSerialization.jsonObject(with: resp.body) as? [[String: Any]],
        adapters.contains(where: { ($0["scale"] as? Double ?? 0.0) > 0.0 })
      else {
        throw LLMError.requestFailed("EG-M LoRA adapter activation check failed")
      }
    }

    private static func isContextOverflow(_ data: Data) -> Bool {
      let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
      if (json?["error"] as? [String: Any])?["type"] as? String == "exceed_context_size_error" {
        return true
      }
      return OllamaConnector.isContextOverflow(String(decoding: data, as: UTF8.self))
    }
  }
}
