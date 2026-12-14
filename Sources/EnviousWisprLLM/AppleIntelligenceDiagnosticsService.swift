import EnviousWisprCore
import Foundation
import os

#if canImport(FoundationModels)
  import FoundationModels
#endif

/// Runs layered gate checks to produce a structured Apple Intelligence availability report.
/// Each gate returns an AIGateResult with explicit status and failure reasons.
///
/// Gate stages:
/// 1. Build/Binary — was FoundationModels compiled in?
/// 2. OS/Runtime Preconditions — is macOS version sufficient? (compile-time framework gate)
/// 3. Device Eligibility — is this device eligible for Apple Intelligence? (locale deferred)
/// 4. Model Access — can a LanguageModelSession be created?
/// 5. Functional Probe — can a minimal generation succeed? (timeout-bounded)
///
/// Limb: never throws, never blocks indefinitely. Returns a report regardless of outcome.
/// Telemetry/breadcrumbs are NOT emitted here — the coordinator owns that responsibility.
public enum AppleIntelligenceDiagnosticsService {

  /// Timeout budget for the functional probe (Stage 5).
  private static let probeTimeoutSeconds: TimeInterval = 3.0

  /// Overall timeout budget for the entire diagnostics run (default 10s).
  /// If elapsed time exceeds this, remaining gates get .timedOut status.
  private static let totalTimeoutSeconds: TimeInterval = 10.0

  /// Stage 4 timeout budget (session creation).
  private static let sessionTimeoutSeconds: TimeInterval = 2.0

  /// Run all gate checks and produce a structured report.
  /// Async because stages 4-5 may need to create sessions / run generation.
  public static func runDiagnostics() async -> AppleIntelligenceAvailabilityReport {
    let start = CFAbsoluteTimeGetCurrent()
    let overallDeadline = ContinuousClock.now.advanced(by: .seconds(totalTimeoutSeconds))
    let osVersion = currentOSVersion()
    let hardwareClass = currentHardwareClass()

    // Stage 1: Build / Binary Gate
    let buildResult = checkBuildGate()

    // Stage 2: OS / Runtime Preconditions Gate
    let runtimeResult: AIGateResult
    if ContinuousClock.now < overallDeadline {
      runtimeResult = checkOSRuntimeGate()
    } else {
      runtimeResult = .timedOut(summary: "Not run — total budget expired")
    }

    // Stage 3: Device Eligibility Gate
    let eligibilityResult: AIGateResult
    if buildResult.status == .passed && runtimeResult.status == .passed {
      if ContinuousClock.now < overallDeadline {
        eligibilityResult = checkEligibilityGate()
      } else {
        eligibilityResult = .timedOut(summary: "Not run — total budget expired")
      }
    } else {
      eligibilityResult = .skipped(summary: "Skipped — build or runtime gate failed")
    }

    // Stage 4: Model Access Gate (with per-stage timeout)
    let modelAccessResult: AIGateResult
    if eligibilityResult.status == .passed {
      if Task.isCancelled {
        modelAccessResult = .timedOut(summary: "Not run — cancelled")
      } else if ContinuousClock.now < overallDeadline {
        modelAccessResult = await checkModelAccessGateWithTimeout(overallDeadline: overallDeadline)
      } else {
        modelAccessResult = .timedOut(summary: "Not run — total budget expired")
      }
    } else {
      modelAccessResult = .skipped(summary: "Skipped — eligibility gate did not pass")
    }

    // Stage 5: Functional Probe Gate (async, timeout-bounded)
    var probeResult: AIGateResult
    if modelAccessResult.status == .passed {
      if Task.isCancelled {
        probeResult = .timedOut(summary: "Not run — cancelled")
      } else if ContinuousClock.now < overallDeadline {
        probeResult = await checkFunctionalProbeGate(overallDeadline: overallDeadline)
      } else {
        probeResult = .timedOut(summary: "Not run — total budget expired")
      }
    } else {
      probeResult = .skipped(summary: "Skipped — model access gate did not pass")
    }

    // Never report `.available` if cancelled right as Stage 5 won (#5027).
    if Task.isCancelled, probeResult.status == .passed {
      probeResult = .timedOut(summary: "Probe cancelled", durationMs: probeResult.durationMs)
    }

    let gates = AIGateSet(
      build: buildResult,
      runtime: runtimeResult,
      eligibility: eligibilityResult,
      modelAccess: modelAccessResult,
      functionalProbe: probeResult
    )

    // Dedupe while preserving order — prevents noisy telemetry from duplicate reasons
    var seen = Set<AIFailureReason>()
    let failureReasons = gates.allGates.flatMap { $0.result.reasons }.filter {
      seen.insert($0).inserted
    }

    let overallStatus = AppleIntelligenceAvailabilityReport.deriveOverallStatus(from: gates)
    let durationMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)

    return AppleIntelligenceAvailabilityReport(
      overallStatus: overallStatus,
      gates: gates,
      failureReasons: failureReasons,
      osVersion: osVersion,
      hardwareClass: hardwareClass,
      checkDurationMs: durationMs
    )
  }

  /// Synchronous availability snapshot for the `app.launched` telemetry event.
  /// Runs ONLY the synchronous gates (build, OS-runtime, eligibility) + the
  /// synchronous `sysctl` hardware read — never the async model-access (Stage 4)
  /// or functional-probe (Stage 5) stages. Eligibility
  /// (`SystemLanguageModel.default.availability`) is read ONLY when capable, so
  /// the non-macOS-26 fallback path is never hit.
  /// CALLER CONTRACT: not guaranteed fast (the eligibility read may touch a
  /// system framework), so the launch call site computes this OFF the main thread.
  public static func launchSnapshot() -> LaunchAvailabilitySnapshot {
    let hardwareClass = currentHardwareClass()
    let build = checkBuildGate()
    let runtime = build.status == .passed ? checkOSRuntimeGate() : nil
    let frameworkAndOS = build.status == .passed && runtime?.status == .passed
    // Read eligibility (synchronous SystemLanguageModel.availability) only when
    // framework + OS allow it. Its failure REASON distinguishes genuine hardware
    // ineligibility (NOT capable) from a capable device that is merely turned off
    // or still downloading the model (capable, not enabled).
    let eligibility = frameworkAndOS ? checkEligibilityGate() : nil
    let deviceIneligible =
      eligibility?.reasons.contains(.deviceNotEligible) == true
      || eligibility?.reasons.contains(.unsupportedHardware) == true
    let isCapable = frameworkAndOS && !deviceIneligible
    let isEnabled = eligibility?.status == .passed
    return LaunchAvailabilitySnapshot(
      hardwareClass: hardwareClass, deviceModel: currentDeviceModel(),
      isCapable: isCapable, isEnabled: isEnabled,
      liveAvailability: liveAvailability(eligibility: eligibility))
  }

  /// The eligibility gate's answer, typed (#3897). Nil means the gate was not run (no
  /// framework, or below macOS 26).
  static func liveAvailability(eligibility: AIGateResult?) -> AppleIntelligenceLiveAvailability {
    guard let eligibility else { return .unsupported }
    if eligibility.status == .passed { return .available }
    let reasons = eligibility.reasons
    if reasons.contains(.deviceNotEligible) || reasons.contains(.unsupportedHardware) {
      return .notEligible
    }
    if reasons.contains(.appleIntelligenceDisabled) { return .disabled }
    if reasons.contains(.modelNotReady) { return .modelNotReady }
    return .unknown
  }

  // MARK: - Stage 1: Build / Binary Gate

  private static func checkBuildGate() -> AIGateResult {
    let start = CFAbsoluteTimeGetCurrent()
    #if canImport(FoundationModels)
      let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
      return .passed(summary: "FoundationModels compiled in", durationMs: ms)
    #else
      let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
      return .failed(
        reasons: [.notCompiledIn], summary: "FoundationModels not compiled in", durationMs: ms)
    #endif
  }

  // MARK: - Stage 2: OS / Runtime Preconditions Gate

  private static func checkOSRuntimeGate() -> AIGateResult {
    let start = CFAbsoluteTimeGetCurrent()
    #if canImport(FoundationModels)
      if #available(macOS 26.0, *) {
        let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        return .passed(summary: "macOS 26+ runtime available", durationMs: ms)
      } else {
        let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        return .failed(reasons: [.unsupportedOS], summary: "macOS 26+ required", durationMs: ms)
      }
    #else
      let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
      return .failed(
        reasons: [.frameworkMissingAtRuntime],
        summary: "FoundationModels framework missing at runtime", durationMs: ms)
    #endif
  }

  // MARK: - Stage 3: Device Eligibility Gate

  private static func checkEligibilityGate() -> AIGateResult {
    #if canImport(FoundationModels)
      if #available(macOS 26.0, *) {
        return checkEligibilityGateImpl()
      }
    #endif
    return .failed(
      reasons: [.unknownError], summary: "Unexpected: eligibility check reached without framework")
  }

  #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private static func checkEligibilityGateImpl() -> AIGateResult {
      let start = CFAbsoluteTimeGetCurrent()
      let model = SystemLanguageModel.default

      switch model.availability {
      case .available:
        let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        return .passed(summary: "Device eligible, Apple Intelligence enabled", durationMs: ms)

      case .unavailable(let reason):
        let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        switch reason {
        case .deviceNotEligible:
          return .failed(
            reasons: [.deviceNotEligible], summary: "Device not eligible for Apple Intelligence",
            durationMs: ms)
        case .appleIntelligenceNotEnabled:
          return .failed(
            reasons: [.appleIntelligenceDisabled],
            summary: "Apple Intelligence not enabled in System Settings", durationMs: ms)
        case .modelNotReady:
          return .failed(
            reasons: [.modelNotReady], summary: "Model not ready (may still be downloading)",
            durationMs: ms)
        @unknown default:
          return .failed(
            reasons: [.unknownError], summary: "Unknown unavailability reason from system",
            durationMs: ms)
        }
      }
    }
  #endif

  // MARK: - Stage 4: Model Access Gate

  private static func checkModelAccessGateWithTimeout(overallDeadline: ContinuousClock.Instant)
    async -> AIGateResult
  {
    #if canImport(FoundationModels)
      if #available(macOS 26.0, *) {
        return await checkModelAccessGateWithTimeoutImpl(overallDeadline: overallDeadline)
      }
    #endif
    return .failed(
      reasons: [.modelAccessFailed],
      summary: "Unexpected: model access check reached without framework")
  }

  /// Coordinates exclusive physical access to Apple `FoundationModels` diagnostics calls (#5027).
  /// One lock tracks `.idle`, `.claiming(UUID)`, and `.running(UUID)` so timeout/cancel release
  /// never races with worker entry and overlapping retries wait within budget instead of piling up
  /// concurrent sessions.
  package final class PhysicalGateSlot: @unchecked Sendable {
    private enum State: Equatable {
      case idle
      case claiming(UUID)
      case running(UUID)
    }

    private let lock = NSLock()
    private var state: State = .idle
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]

    package init() {}

    func acquireClaim(
      until deadline: ContinuousClock.Instant,
      waitForBudget: (@Sendable () async throws -> Void)? = nil
    ) async -> UUID? {
      if Task.isCancelled || (waitForBudget == nil && ContinuousClock.now >= deadline) { return nil }
      let claimToken = UUID()
      if tryClaimIdle(claimToken) { return claimToken }
      let won = await withCancellableDeadlineImpl(
        seconds: 0, deadline: deadline, waitForDeadline: waitForBudget
      ) {
        while true {
          if Task.isCancelled || CancellableDeadlineScope.isAborted { return false }
          if self.tryClaimIdle(claimToken) { return true }
          let waiterID = UUID()
          await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
              let resumeNow = self.lock.withLock { () -> Bool in
                if Task.isCancelled || CancellableDeadlineScope.isAborted { return true }
                if case .idle = self.state { return true }
                self.waiters[waiterID] = continuation
                return false
              }
              if resumeNow { continuation.resume() }
            }
          } onCancel: {
            self.cancelWaiter(id: waiterID)
          }
        }
      }
      if case .completed(true) = won {
        return claimToken
      }
      releaseClaimIfUnstarted(claimToken)
      return nil
    }

    func enterIfClaimed(_ token: UUID) -> Bool {
      lock.withLock {
        guard case .claiming(token) = state, !CancellableDeadlineScope.isAborted, !Task.isCancelled
        else { return false }
        state = .running(token)
        return true
      }
    }

    func releaseClaimIfUnstarted(_ token: UUID) {
      let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
        guard case .claiming(token) = state else { return [] }
        return resetToIdleAndDrainWaitersLocked()
      }
      for continuation in resumed { continuation.resume() }
    }

    func releaseRunning(_ token: UUID) {
      let resumed = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
        guard case .running(token) = state else { return [] }
        return resetToIdleAndDrainWaitersLocked()
      }
      for continuation in resumed { continuation.resume() }
    }

    private func tryClaimIdle(_ token: UUID) -> Bool {
      lock.withLock {
        guard !Task.isCancelled, !CancellableDeadlineScope.isAborted else { return false }
        guard case .idle = state else { return false }
        state = .claiming(token)
        return true
      }
    }

    private func cancelWaiter(id: UUID) {
      let continuation = lock.withLock { waiters.removeValue(forKey: id) }
      continuation?.resume()
    }

    private func resetToIdleAndDrainWaitersLocked() -> [CheckedContinuation<Void, Never>] {
      state = .idle
      guard !waiters.isEmpty else { return [] }
      let drained = Array(waiters.values)
      waiters.removeAll()
      return drained
    }
  }

  /// Shared process-wide diagnostics physical gate (#5027).
  package static let defaultPhysicalGateSlot = PhysicalGateSlot()

  /// Runs one diagnostics gate under `withCancellableDeadlineImpl` (#5027), returning `.timedOut` on
  /// timeout or cancellation without awaiting an abandoned `FoundationModels` child on macOS 26.
  /// If an earlier physical call is still running, waits up to `slotBudgetSeconds` before failing.
  package static func gateWithinDeadline(
    seconds: TimeInterval,
    slotBudgetSeconds: TimeInterval? = nil,
    overallDeadline: ContinuousClock.Instant? = nil,
    timeoutSummary: String,
    physicalSlot: PhysicalGateSlot = defaultPhysicalGateSlot,
    waitForSlot: (@Sendable () async throws -> Void)? = nil,
    waitForDeadline: (@Sendable () async throws -> Void)? = nil,
    onPhysicalExit: (@Sendable () -> Void)? = nil,
    operation: @escaping @Sendable () async -> AIGateResult
  ) async -> AIGateResult {
    let start = CFAbsoluteTimeGetCurrent()
    let resolvedOverallDeadline =
      overallDeadline ?? ContinuousClock.now.advanced(by: .seconds(slotBudgetSeconds ?? seconds))
    guard !Task.isCancelled,
      waitForDeadline != nil || ContinuousClock.now < resolvedOverallDeadline
    else {
      return .timedOut(summary: timeoutSummary, durationMs: 0)
    }
    guard
      let claimToken = await physicalSlot.acquireClaim(
        until: resolvedOverallDeadline, waitForBudget: waitForSlot)
    else {
      let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
      return .timedOut(summary: timeoutSummary, durationMs: ms)
    }
    let stageDeadline = min(
      ContinuousClock.now.advanced(by: .seconds(seconds)), resolvedOverallDeadline)
    if waitForDeadline == nil, ContinuousClock.now >= stageDeadline {
      physicalSlot.releaseClaimIfUnstarted(claimToken)
      let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
      return .timedOut(summary: timeoutSummary, durationMs: ms)
    }
    let outcome = await withCancellableDeadlineImpl(
      seconds: seconds, deadline: stageDeadline, waitForDeadline: waitForDeadline
    ) {
      guard physicalSlot.enterIfClaimed(claimToken) else {
        physicalSlot.releaseClaimIfUnstarted(claimToken)
        return AIGateResult.timedOut(summary: timeoutSummary, durationMs: 0)
      }
      defer {
        physicalSlot.releaseRunning(claimToken)
        onPhysicalExit?()
      }
      return await operation()
    }
    physicalSlot.releaseClaimIfUnstarted(claimToken)
    switch outcome {
    case .completed(let result):
      return result
    case .timedOut, .cancelled:
      let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
      return .timedOut(summary: timeoutSummary, durationMs: ms)
    }
  }

  #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private static func checkModelAccessGateWithTimeoutImpl(
      overallDeadline: ContinuousClock.Instant
    ) async -> AIGateResult {
      let start = CFAbsoluteTimeGetCurrent()
      return await gateWithinDeadline(
        seconds: sessionTimeoutSeconds,
        overallDeadline: overallDeadline,
        timeoutSummary: "Session creation timed out after \(Int(sessionTimeoutSeconds))s"
      ) { @Sendable in
        _ = LanguageModelSession(
          model: .default,
          instructions: "You are a diagnostic probe."
        )
        let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        return .passed(summary: "Session created successfully", durationMs: ms)
      }
    }
  #endif

  // MARK: - Stage 5: Functional Probe Gate

  private static func checkFunctionalProbeGate(overallDeadline: ContinuousClock.Instant)
    async -> AIGateResult
  {
    #if canImport(FoundationModels)
      if #available(macOS 26.0, *) {
        return await checkFunctionalProbeGateImpl(overallDeadline: overallDeadline)
      }
    #endif
    return .skipped(summary: "Functional probe not available without framework")
  }

  #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private static func checkFunctionalProbeGateImpl(overallDeadline: ContinuousClock.Instant)
      async -> AIGateResult
    {
      let start = CFAbsoluteTimeGetCurrent()
      return await gateWithinDeadline(
        seconds: probeTimeoutSeconds,
        overallDeadline: overallDeadline,
        timeoutSummary: "Probe timed out after \(Int(probeTimeoutSeconds))s"
      ) { @Sendable in
        do {
          let session = LanguageModelSession(
            model: .default,
            instructions: "Respond with exactly the word OK."
          )
          guard !Task.isCancelled, !CancellableDeadlineScope.isAborted else {
            let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
            return .timedOut(
              summary: "Probe timed out after \(Int(probeTimeoutSeconds))s", durationMs: ms)
          }
          let response = try await session.respond(to: "Probe")
          let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
          let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
          if text.isEmpty {
            return .failed(
              reasons: [.generationFailed], summary: "Probe returned empty response",
              durationMs: ms)
          }
          let normalized = text.lowercased()
          let isValidProbe =
            normalized == "ok" || normalized == "ok." || normalized.hasPrefix("ok")
          if isValidProbe {
            return .passed(summary: "Probe succeeded", durationMs: ms)
          } else {
            return .passed(
              summary: "Probe returned unexpected content: \(text.prefix(30))", durationMs: ms)
          }
        } catch {
          let ms = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
          return .failed(
            reasons: [.generationFailed],
            summary: "Probe generation failed: \(error.localizedDescription)", durationMs: ms)
        }
      }
    }
  #endif

  // MARK: - Environment Helpers

  private static func currentOSVersion() -> String {
    let v = ProcessInfo.processInfo.operatingSystemVersion
    return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
  }

  private static func currentHardwareClass() -> String { sysctlString("hw.machine") }

  private static func currentDeviceModel() -> String { sysctlString("hw.model") }

  /// One sysctl string reader for both hardware keys.
  ///
  /// Written as one function rather than two near-identical bodies: the
  /// NUL-trimming and the sign-flip from `CChar` are the parts that are easy to
  /// get subtly wrong, and a second copy is a second chance to get them wrong.
  ///
  /// Returns "unknown" rather than an empty string when the key is missing or the
  /// read fails, so a failed read is distinguishable in the data from a machine
  /// that genuinely reported nothing. An empty string would silently group with
  /// every other empty value.
  private static func sysctlString(_ key: String) -> String {
    var size: size_t = 0
    guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else { return "unknown" }
    var buffer = [CChar](repeating: 0, count: size)
    guard sysctlbyname(key, &buffer, &size, nil, 0) == 0 else { return "unknown" }
    let value = String(
      decoding: buffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    return value.isEmpty ? "unknown" : value
  }
}
