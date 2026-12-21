#if DEBUG

  import EnviousWisprASR
  import EnviousWisprAudio
  import EnviousWisprCore
  import EnviousWisprLLM
  import EnviousWisprLocalPolish
  import EnviousWisprPipeline
  import EnviousWisprPostProcessing
  import EnviousWisprServices
  import Darwin
  import Foundation
  import Network

  /// V2 fault-injection control surface (issue #291).
  ///
  /// A tiny localhost command listener that exists only in DEBUG builds and
  /// only starts when the launching environment sets `EW_FAULT_INJECTION=1`.
  /// Production builds compile this entire file out — verified post-build via
  /// `nm` symbol grep against the release binary.
  ///
  /// **Security posture:**
  /// - `#if DEBUG` (entire file) — release binaries lack the symbols entirely.
  /// - Env-gated: must launch with `EW_FAULT_INJECTION=1` to start at all.
  /// - Loopback only: binds 127.0.0.1, refuses non-loopback peers.
  /// - Per-launch token: a 32-byte hex token is written atomically to
  ///   `~/Library/Logs/EnviousWispr/fault-token-<pid>` with `0600` perms.
  ///   Every command must carry the matching token in its first line.
  ///   Token file is deleted on `stop()`.
  /// - Fixed command set (no arbitrary RPC, no method invocation, no shell escape):
  ///   `qualification_child_trap` (owned ready child only),
  ///   `qualification_trap`, `qualification_abort` (one-shot fatal controls after reply delivery),
  ///   `force_cancel`, `query_state`,
  ///   `force_zero_fill(mode,N,trialID)`, `query_fault_status(trialID)` (#1317
  ///   proof-bench; the last two drive the DEBUG all-zero injector directly on
  ///   the in-process `AudioCaptureManager` — #1543); `fail_batch_decode(backend)`,
  ///   `fail_every_batch_decode(backend)`, `clear_batch_decode_fault(backend,trialID)`,
  ///   `hold_batch_decode(backend,trialID)`, `release_batch_decode(backend,trialID)`,
  ///   `query_batch_decode_fault(backend,trialID)`, `query_batch_decode_attempts(backend)`
  ///   (#1707 Phase 2 — the shared-backend overlap Live UAT oracle, §3.2a-i,
  ///   plus the content-free attempt-identity check, Codex r4; all seven
  ///   route to the ONE `BatchDecodeFaultController`); `force_recovery_key_fault(status)`
  ///   (#1707 Phase 3 — arms the NEXT crash-recovery Keychain read to fail
  ///   with the given OSStatus, simulating a locked-keychain-state read
  ///   without a real signed-release Data-Protection-Keychain);
  ///   `force_default_input_absent`, `clear_default_input_absent` (#1714 —
  ///   force the input resolver to see no system default so the list-fallback
  ///   rung actually runs in Live UAT; both refuse while capture is active and
  ///   tear down any idle warm source first); `force_reuse_imported_only`,
  ///   `force_reuse_drop_next_sampled_row`, `clear_reuse_fault` (#3106 — the
  ///   imported-only History and deleted-after-render reuse cases);
  ///   `force_cohere_load_failure`, `force_cohere_repeated_result` (#5414 one-shot forced Cohere
  ///   faults held by `BatchDecodeFaultController.cohereFaults`);
  ///   `whisper_memory_pressure` (#3735 — delivers ONE memory-pressure event to the
  ///   composed Whisper backend through its real handler, so the authorized idle unload
  ///   is Live-UAT testable without allocating memory across the whole Mac);
  ///   `block_main_ms(N)` (#5354: blocks the main thread for N ms, 1 to 5000, so the
  ///   recording pill's lips can be measured settling while the app is busy).
  /// - Each command dispatches to `@MainActor` via `Task { @MainActor in ... }`
  ///   so command handling matches the actor isolation of the seams it drives.
  ///
  /// **Wire protocol** (text, line-delimited, single command per connection):
  /// ```
  /// <token>\n
  /// <command>\n
  /// ```
  /// Reply is one line: `OK\n`, `OK <state>\n` (for `query_state`), or
  /// `ERR <reason>\n`. Connection is closed by the listener after the reply.
  ///
  /// Drives Lane A scenarios in `Tests/RuntimeUAT/faultInjection.py`.
  @MainActor
  final class DebugFaultEndpoint {

    // MARK: - Dependencies (concrete manager/pipeline types — DEBUG seams live here)

    private let audioCapture: AudioCaptureManager?
    private let drivers: DictationDriverRoster
    private let activeBackend: () -> ASRBackendType
    /// #1707 Phase 2: DEBUG fault-injection oracle (§11.1/§3.2a-i) — the SOLE
    /// dispatch target for every `*_batch_decode*` command below.
    private let batchDecodeFaultController: BatchDecodeFaultController?
    /// #3735: one memory-pressure event on the composed Whisper backend; returns whether the
    /// model is still ready afterwards.
    private let whisperMemoryPressure: (@MainActor () async -> Bool)?

    // MARK: - Listener state

    enum QualificationAction: String {
      case trap
      case abort
    }

    private var pendingQualification: (id: UUID, action: QualificationAction)?
    private var qualificationTriggered = false
    private let qualificationAction: ((QualificationAction) -> Void)?
    private let qualificationChildTrap:
      (@MainActor () async -> LocalPolishProcessManager.QualificationChildSignal?)?

    /// #4021: arms a one-shot stall on the shared Core Audio lane (`force_core_audio_stall`).
    private let coreAudioStall: ((Duration) -> Void)?
    /// #4601 §3.9: arms a one-shot stall for ONE audio-unit lane operation (a microphone open,
    /// its release, or one named read). Only a job of that operation consumes it.
    private let audioUnitStall: ((AudioUnitLane.Operation, Duration) -> Void)?
    private var listener: NWListener?
    private let port: UInt16
    private let token: String
    private let tokenPath: URL
    private let queue = DispatchQueue(label: "com.enviouswispr.debug.fault-endpoint")

    /// Construct the endpoint. The audio manager ref is optional so
    /// the endpoint still functions in environments where the heart-path is
    /// stubbed out (preview/test app builds); commands targeting absent
    /// dependencies reply `ERR no_dependency`.
    init(
      audioCapture: AudioCaptureManager?,
      drivers: DictationDriverRoster,
      activeBackend: @escaping () -> ASRBackendType,
      port: UInt16 = 8765,
      batchDecodeFaultController: BatchDecodeFaultController? = nil,
      whisperMemoryPressure: (@MainActor () async -> Bool)? = nil,
      qualificationAction: ((QualificationAction) -> Void)? = nil,
      qualificationChildTrap:
        (@MainActor () async -> LocalPolishProcessManager.QualificationChildSignal?)? = nil,
      coreAudioStall: ((Duration) -> Void)? = nil,
      audioUnitStall: ((AudioUnitLane.Operation, Duration) -> Void)? = nil
    ) {
      self.coreAudioStall = coreAudioStall
      self.audioUnitStall = audioUnitStall
      self.qualificationChildTrap = qualificationChildTrap
      self.qualificationAction = qualificationAction
      self.audioCapture = audioCapture
      self.drivers = drivers
      self.activeBackend = activeBackend
      self.port = port
      self.batchDecodeFaultController = batchDecodeFaultController
      self.whisperMemoryPressure = whisperMemoryPressure
      self.token = Self.generateToken()
      self.tokenPath = Self.tokenURL(pid: ProcessInfo.processInfo.processIdentifier)
    }

    /// Returns true when the launching environment has opted in.
    static var isRequested: Bool {
      ProcessInfo.processInfo.environment["EW_FAULT_INJECTION"] == "1"
    }

    /// Bind the loopback listener and write the per-launch token file.
    /// Idempotent — calling twice is a no-op after the first successful start.
    func start() {
      guard listener == nil else { return }

      do {
        try writeTokenFile()
      } catch {
        Task {
          await AppLogger.shared.log(
            "[DebugFaultEndpoint] failed to write token file: \(error)",
            level: .info, category: "Debug"
          )
        }
        return
      }

      let params = NWParameters.tcp
      params.requiredInterfaceType = .loopback
      params.acceptLocalOnly = true

      do {
        let listener = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        listener.newConnectionHandler = { [weak self] conn in
          // newConnectionHandler runs on `queue` (nonisolated). Hop to MainActor
          // before touching this @MainActor type.
          Task { @MainActor in
            self?.accept(connection: conn)
          }
        }
        listener.start(queue: queue)
        self.listener = listener
        Task {
          await AppLogger.shared.log(
            "[DebugFaultEndpoint] started on 127.0.0.1:\(port) (token at \(tokenPath.path))",
            level: .info, category: "Debug"
          )
        }
      } catch {
        Task {
          await AppLogger.shared.log(
            "[DebugFaultEndpoint] failed to bind: \(error)",
            level: .info, category: "Debug"
          )
        }
        try? FileManager.default.removeItem(at: tokenPath)
      }
    }

    /// Tear down the listener and remove the token file. Safe to call multiple
    /// times — wired into `applicationWillTerminate`.
    func stop() {
      pendingQualification = nil
      listener?.cancel()
      listener = nil
      try? FileManager.default.removeItem(at: tokenPath)
    }

    // MARK: - Connection handling

    /// Maximum bytes for a single fault-injection request. Tokens are 64
    /// hex chars + "\n" + a short command + "\n" — well under 512.
    private nonisolated static let maxRequestBytes = 512

    private func accept(connection conn: NWConnection) {
      conn.start(queue: queue)
      readRequest(on: conn, accumulated: Data())
    }

    /// Drain the connection until we see the second newline (two-line
    /// request) or the buffer cap. TCP can split a small request across
    /// segments; the prior single `recv` parsed partial data as
    /// malformed/auth-failed and closed the connection, causing
    /// intermittent harness failures (Codex P2 feedback on PR #544).
    private func readRequest(on conn: NWConnection, accumulated: Data) {
      conn.receive(
        minimumIncompleteLength: 1, maximumLength: Self.maxRequestBytes
      ) { [weak self] data, _, isComplete, error in
        guard let self else {
          conn.cancel()
          return
        }
        guard error == nil else {
          conn.cancel()
          return
        }
        var buffer = accumulated
        if let data, !data.isEmpty {
          buffer.append(data)
        }

        let newlineCount = buffer.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        let isFull = newlineCount >= 2 || buffer.count >= Self.maxRequestBytes

        if isFull || isComplete {
          guard !buffer.isEmpty else {
            conn.cancel()
            return
          }
          let request = String(decoding: buffer, as: UTF8.self)
          Task { @MainActor in
            let previousArmID = self.pendingQualification?.id
            let reply = await self.handle(request: request)
            let armID =
              reply == "OK qualification_armed" && self.pendingQualification?.id != previousArmID
              ? self.pendingQualification?.id : nil
            let payload = (reply + "\n").data(using: .utf8) ?? Data()
            conn.send(
              content: payload,
              completion: .contentProcessed { error in
                conn.cancel()
                Task { @MainActor in
                  self.completeQualificationReply(id: armID, succeeded: error == nil)
                }
              }
            )
          }
        } else {
          // Need more data; keep draining.
          Task { @MainActor in
            self.readRequest(on: conn, accumulated: buffer)
          }
        }
      }
    }

    /// Parse a two-line request and dispatch to the matching seam. Returns the
    /// reply line (without trailing newline).
    /// #1714 test seam: drive command routing without a live socket. The whole
    /// file is already `#if DEBUG`, so this widens nothing in a release build.
    /// Prepends the endpoint's own token so a test cannot accidentally assert
    /// the auth failure while believing it tested routing.
    func handleForTesting(command: String) async -> String {
      await handle(request: "\(token)\n\(command)")
    }

    /// Exercise the authenticated request and its real reply-completion boundary without a socket.
    func qualificationRequestForTesting(command: String, authenticated: Bool = true) async
      -> (reply: String, armID: UUID?)
    {
      let previousArmID = pendingQualification?.id
      let requestToken = authenticated ? token : "invalid-token"
      let reply = await handle(request: "\(requestToken)\n\(command)")
      return (
        reply,
        reply == "OK qualification_armed" && pendingQualification?.id != previousArmID
          ? pendingQualification?.id : nil
      )
    }

    func completeQualificationReply(id: UUID?, succeeded: Bool) {
      guard let id, let pending = pendingQualification, pending.id == id else { return }
      pendingQualification = nil
      guard succeeded else { return }
      qualificationTriggered = true
      if let qualificationAction {
        qualificationAction(pending.action)
        return
      }
      switch pending.action {
      case .trap: Self.qualificationTrap()
      case .abort: Self.qualificationAbort()
      }
    }

    @inline(never)
    private static func qualificationTrap() -> Never {
      fatalError("EW synthetic host trap")
    }

    @inline(never)
    private static func qualificationAbort() -> Never {
      Darwin.abort()
    }

    private func handle(request: String) async -> String {
      let lines = request.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
      guard lines.count == 2 else { return "ERR malformed" }
      guard String(lines[0]) == token else { return "ERR auth" }

      let cmd = lines[1].trimmingCharacters(in: .whitespacesAndNewlines)
      switch cmd {
      case "qualification_child_trap":
        guard let qualificationChildTrap else { return "ERR no_dependency" }
        guard let fact = await qualificationChildTrap() else {
          return "ERR no_owned_ready_process"
        }
        return
          "OK qualification_child_signal pid=\(fact.pid) generation=\(fact.generation) role=\(fact.role)"

      case "qualification_trap", "qualification_abort":
        guard pendingQualification == nil, !qualificationTriggered else {
          return "ERR qualification_already_armed"
        }
        let action: QualificationAction = cmd == "qualification_trap" ? .trap : .abort
        pendingQualification = (UUID(), action)
        return "OK qualification_armed"

      case "bluetooth_cancel_before_allocation":
        guard let audioCapture else { return "ERR no_dependency" }
        return audioCapture.armBluetoothCancellationTrial() ? "OK" : "ERR unavailable"

      case "force_cancel":
        await drivers.driver(for: activeBackend()).forceCancelNow()
        return "OK"

      // #2207 Live UAT. Arms a ONE-SHOT readiness-postcondition failure: the
      // next `ActiveEngineOperation.load` returns from its real loader and then
      // reads readiness as false, so the production guard throws
      // `ASREngineNotReadyAfterLoadError` and crash recovery must RETAIN the
      // recording and spend one retry instead of deleting it. Staging that race
      // by hand is impossible — it lives between two adjacent statements.
      // Presents the production `autoStopUnavailable` notice — the only in-panel
      // notice armed `dismissAfter: 4.0`, so the only one whose clear leaves the
      // pill on screen. Refuses before installation; inert with no recording.
      case "force_auto_stop_unavailable_notice":
        guard let present = DebugOverlayStaging.presentAutoStopUnavailableNotice else {
          return "ERR notice handle not installed"
        }
        // Inert with no recording on screen, which is production behaviour and
        // not something this seam may paper over.
        present()
        return "OK"

      case "force_readiness_lost":
        ActiveEngineOperation.forceNextReadinessLost = true
        return "OK"

      case "clear_readiness_lost":
        ActiveEngineOperation.forceNextReadinessLost = false
        return "OK"

      // #1714: force / clear "no system default input". Both refuse while
      // capture is active and tear the warm source down before acknowledging,
      // because a still-warm source would skip resolution entirely and the UAT
      // would report a pass having tested nothing.
      case "force_default_input_absent":
        guard let audioCapture else { return "ERR no_dependency" }
        return audioCapture.debugSetDefaultInputAbsent(true) ? "OK" : "ERR capture_active"

      // #1946 Live UAT. Makes the casing deadline miss DETERMINISTIC instead of
      // waiting for a loaded machine to produce one: at load 3.7-9.3 across 8
      // real dictations it never fired, so a load-based reproduction cannot
      // prove the trace works in the shipped app.
      //
      // Arms the DICTIONARY consultation to block. That is the one closure whose
      // stall must produce `stuck=dictionary`, so any other name in the trace is
      // a real defect rather than a quirk of the harness.
      case let cmd where cmd.hasPrefix("force_oracle_delay("):
        guard let arg = parseStringArgCommand(cmd, prefix: "force_oracle_delay("),
          let ms = Double(arg), ms > 0, ms <= 5000
        else { return "ERR bad_arg" }
        // Order is load-bearing and documented on the seam: `resetForTesting`
        // CLEARS any override, so it must run first.
        SeamCasingOracleRuntime.resetForTesting()
        // The reset cannot stop a preparation already running (launch prewarm, or
        // another language), and keeps its claim (#3417); while it runs every
        // snapshot answers `oracleWarming`. Answer `OK` only once it has left, so
        // the promise below holds; refuse rather than acknowledge early. 3 s, under
        // the 5 s socket timeout in `Tests/RuntimeUAT/faultInjection.py`, so a
        // driver reads `ERR busy` rather than an empty reply. Commands are assumed
        // to arrive one at a time from one driver: a `clear_oracle_delay` sent
        // while this waits is undone when it resumes.
        guard await SeamCasingOracleRuntime.waitUntilNoBuilderForTesting(timeout: .seconds(3))
        else {
          return "ERR busy"
        }
        let slow = SeamCasingOracle.delayingDictionaryForFaultInjection(milliseconds: ms)
        // The override alone is NOT enough, and the first version of this command
        // shipped that bug: `resetForTesting` clears every prepared phase, so the
        // next dictation's `snapshot(for:)` merely QUEUES preparation and answers
        // `.oracleWarming` — it never reaches the delayed dictionary. The observed
        // symptom was a wasted sacrificial dictation before the fault took effect,
        // visible as `case_skipped:oracle_warming` in the run that was supposed to
        // stall (cloud review; and it is in this session's own UAT logs).
        //
        // `installForTesting` publishes a READY oracle directly, so `OK` means the
        // NEXT dictation stalls. A command that acknowledges before it is armed is
        // a lie to whoever scripts against it.
        SeamCasingOracleRuntime.installForTesting(slow, for: "en")
        // Kept as well, so a non-English dictation prepared later stalls too
        // rather than quietly answering from a real dictionary.
        SeamCasingOracleRuntime.setPreparationOverrideForTesting { _ in slow }
        return "OK"

      // #4021 Live UAT: the next admitted Core Audio lane read (device snapshot or microphone
      // check) blocks for N seconds on the lane's own queue, the shape a stuck driver gives the
      // app. Logged when armed here and when it fires (`CoreAudioLane` category).
      //
      // #4601 §3.9: `force_core_audio_stall(N,unit:open)`, `(N,unit:retire)` or
      // `(N,unit:read:<name>)` instead arms the audio-unit lane: the next job of exactly that
      // operation waits N seconds before it runs (a pre-operation delay: it proves the app's
      // callers stay responsive, not how a native callback behaves). Duration and selector are
      // validated before anything is armed; an unknown selector is refused, never redirected.
      case let cmd where cmd.hasPrefix("force_core_audio_stall("):
        if let (arg, selector) = parseTwoStringArgCommand(cmd, prefix: "force_core_audio_stall(") {
          guard let audioUnitStall else { return "ERR no_dependency" }
          guard let seconds = Self.stallSeconds(arg),
            let operation = Self.audioUnitStallOperation(selector)
          else { return "ERR bad_arg" }
          audioUnitStall(operation, .milliseconds(Int(seconds * 1000)))
          await AppLogger.shared.log(
            "fault armed: next unit lane \(selector) job stalls \(arg) s before it runs",
            level: .info, category: "AudioUnitLane")
          return "OK"
        }
        guard let coreAudioStall else { return "ERR no_dependency" }
        guard let arg = parseStringArgCommand(cmd, prefix: "force_core_audio_stall("),
          let seconds = Self.stallSeconds(arg)
        else { return "ERR bad_arg" }
        coreAudioStall(.milliseconds(Int(seconds * 1000)))
        await AppLogger.shared.log(
          "fault armed: next lane read stalls \(arg) s", level: .info, category: "CoreAudioLane")
        return "OK"

      case "clear_oracle_delay":
        SeamCasingOracleRuntime.setPreparationOverrideForTesting(nil)
        SeamCasingOracleRuntime.resetForTesting()
        return "OK"

      case "clear_default_input_absent":
        guard let audioCapture else { return "ERR no_dependency" }
        return audioCapture.debugSetDefaultInputAbsent(false) ? "OK" : "ERR capture_active"

      // #3106 Live UAT: the two reuse cases a driver cannot stage without deleting the founder's
      // History. Each fault is on the INPUT to the real eligibility check / read-by-id.
      case "force_reuse_imported_only":
        TranscriptCoordinator.reuseInputFault = .importedOnly
        return "OK"

      case "force_reuse_drop_next_sampled_row":
        TranscriptCoordinator.reuseInputFault = .dropNextSampledRow
        return "OK"

      case "clear_reuse_fault":
        TranscriptCoordinator.clearReuseInputFault()
        return "OK"

      case "whisper_memory_pressure":
        guard let whisperMemoryPressure else { return "ERR no_dependency" }
        let ready = await whisperMemoryPressure()
        return "OK whisper_ready=\(ready)"

      // #5414: one-shot forced Cohere faults, consumed by the Cohere adapter's next load or decode.
      case "force_cohere_load_failure":
        guard let batchDecodeFaultController else { return "ERR no_dependency" }
        batchDecodeFaultController.cohereFaults.armLoadFailure()
        return "OK"

      case "force_cohere_repeated_result":
        guard let batchDecodeFaultController else { return "ERR no_dependency" }
        batchDecodeFaultController.cohereFaults.armRepeatedResult()
        return "OK"

      case "query_state":
        // One `family=state` pair per family in roster order: `parakeet=… whisper=…` as before.
        let states = drivers.families
          .map { "\($0.rawValue)=\(drivers.driver(for: $0).state)" }
          .joined(separator: " ")
        return "OK \(states) backend=\(activeBackend())"

      default:
        // #5354: block_main_ms(N) holds the main thread for N ms (1 to 5000). The
        // recording pill's lips run on Core Animation and must settle to the logo
        // while this runs; the reply is sent after the block ends.
        if let raw = parseStringArgCommand(cmd, prefix: "block_main_ms(") {
          guard let ms = Int(raw), (1...5000).contains(ms) else { return "ERR bad_duration" }
          // Detached, so each line is written while the main thread is still blocked
          // rather than queued behind it.
          Task.detached {
            await AppLogger.shared.log(
              "[DebugFaultEndpoint] block_main start ms=\(ms)", level: .info, category: "Debug")
          }
          usleep(UInt32(ms) * 1000)
          Task.detached {
            await AppLogger.shared.log(
              "[DebugFaultEndpoint] block_main end ms=\(ms)", level: .info, category: "Debug")
          }
          return "OK blocked_ms=\(ms)"
        }
        // #1317 proof-bench: force_zero_fill(mode,N,trialID) — arm the DEBUG
        // all-zero injector directly on the in-process `AudioCaptureManager`
        // (#1543 — no XPC hop). mode ∈ {zero_from_start, zero_after_samples,
        // zero_next_samples, disarmed}; N is the LIVE sample threshold/budget
        // (ignored for zero_from_start); trialID correlates the later
        // query_fault_status.
        if let arm = parseZeroFillArm(cmd) {
          guard let audioCapture else { return "ERR no_dependency" }
          audioCapture.debugArmZeroFill(mode: arm.mode, n: arm.n, trialID: arm.trialID)
          return "OK"
        }
        // #1317 proof-bench: query_fault_status(trialID) — read the in-process
        // fault status (injector fields + manager source-incarnation). Fails
        // CLOSED to ERR on an absent manager or a trial-id mismatch. "armed" is
        // never evidence of "hit".
        if let trialID = parseStringArgCommand(cmd, prefix: "query_fault_status(") {
          guard let audioCapture else { return "ERR no_dependency" }
          let status = audioCapture.debugFaultStatusSnapshot()
          guard status.trialID == trialID else { return "ERR trial_mismatch" }
          return
            "OK armed=\(status.armed) hit=\(status.hit) trial=\(status.trialID) "
            + "mode=\(status.mode) zeroed=\(status.zeroedSampleCount) "
            + "source_incarnation=\(status.sourceIncarnation) "
            + "capture_source=\(status.captureSourceType)"
        }
        // #1755 chunk 6: crash-boundary commands — the three narrow verbs
        // over the ONE shared CrashBoundaryFaultController. `arm` replies OK
        // only after the acknowledged arm (in-process state + artifact);
        // `query` is a pre-hold diagnostic (the authoritative post-hold read
        // is the external file read, off this MainActor). Boundary strings
        // are validated against the closed five-value enum; anything else is
        // ERR.
        if cmd == "clear_crash_boundary" {
          CrashBoundaryFaultController.shared.clear()
          return "OK"
        }
        if let (boundaryRaw, trialID) = parseTwoStringArgCommand(
          cmd, prefix: "arm_crash_boundary(")
        {
          guard let boundary = CrashBoundary(rawValue: boundaryRaw) else {
            return "ERR unknown_boundary"
          }
          guard CrashBoundaryFaultController.shared.arm(trialID: trialID, boundary: boundary)
          else { return "ERR arm_failed" }
          return "OK"
        }
        if let (boundaryRaw, trialID) = parseTwoStringArgCommand(
          cmd, prefix: "query_crash_boundary(")
        {
          guard let boundary = CrashBoundary(rawValue: boundaryRaw) else {
            return "ERR unknown_boundary"
          }
          let reached = CrashBoundaryFaultController.shared.isReached(
            trialID: trialID, boundary: boundary)
          return "OK reached=\(reached)"
        }
        // #1707 Phase 2 (§11.1/§3.2a-i): the seven batch-decode fault
        // commands, all routing to the ONE `BatchDecodeFaultController` —
        // adapter-boundary forced failures (`fail_batch_decode`/
        // `fail_every_batch_decode`/`clear_batch_decode_fault`/
        // `query_batch_decode_attempts`) and the real-engine-boundary overlap
        // oracle (`hold_batch_decode`/`release_batch_decode`/
        // `query_batch_decode_fault`).
        if let backend = parseBackendArgCommand(cmd, prefix: "fail_batch_decode(") {
          guard let batchDecodeFaultController else { return "ERR no_dependency" }
          batchDecodeFaultController.failNextBatchDecode(backend: backend)
          return "OK"
        }
        if cmd == "fail_whisper_backend" {
          guard let batchDecodeFaultController else { return "ERR no_dependency" }
          batchDecodeFaultController.failWhisperBackendStatus8()
          return "OK"
        }
        if let backend = parseBackendArgCommand(cmd, prefix: "fail_every_batch_decode(") {
          guard let batchDecodeFaultController else { return "ERR no_dependency" }
          batchDecodeFaultController.failEveryBatchDecode(backend: backend)
          return "OK"
        }
        // `clear_batch_decode_fault(<backend>,<trialID>)` clears BOTH the
        // adapter-boundary pending-failure state for `backend` and ALL
        // oracle/trial state (the trial ID is accepted but not needed), so a
        // forgotten trial from one Live UAT scenario cannot leak into the next.
        if let (backend, _) = parseBackendAndTrialArgCommand(
          cmd, prefix: "clear_batch_decode_fault(")
        {
          guard let batchDecodeFaultController else { return "ERR no_dependency" }
          batchDecodeFaultController.clearBatchDecodeFault(backend: backend)
          await batchDecodeFaultController.clearBatchDecodeFault()
          return "OK"
        }
        if let (backend, trialID) = parseBackendAndTrialArgCommand(
          cmd, prefix: "hold_batch_decode(")
        {
          guard let batchDecodeFaultController else { return "ERR no_dependency" }
          // Acknowledged-arm barrier: this reply fires only AFTER the arm has
          // landed (across XPC for Parakeet), so a caller that waits for it
          // is guaranteed the arm took effect before triggering the next real
          // transcription call.
          await batchDecodeFaultController.holdBatchDecode(backend: backend, trialID: trialID)
          return "OK"
        }
        if let (backend, trialID) = parseBackendAndTrialArgCommand(
          cmd, prefix: "release_batch_decode(")
        {
          guard let batchDecodeFaultController else { return "ERR no_dependency" }
          await batchDecodeFaultController.releaseBatchDecode(backend: backend, trialID: trialID)
          return "OK"
        }
        if let (backend, trialID) = parseBackendAndTrialArgCommand(
          cmd, prefix: "query_batch_decode_fault(")
        {
          guard let batchDecodeFaultController else { return "ERR no_dependency" }
          let r = await batchDecodeFaultController.queryBatchDecodeFault(
            backend: backend, trialID: trialID)
          return Self.formatBatchDecodeFaultQueryReply(r)
        }
        // #1707 Phase 2 (Codex r4): content-free sample counts for every real
        // batch-decode attempt this backend has issued, oldest first — lets a
        // Live UAT test confirm the retry decoded the SAME captured audio as
        // the failed attempt (never a synthetic stand-in), without exposing
        // any transcript text.
        if let backend = parseBackendArgCommand(cmd, prefix: "query_batch_decode_attempts(") {
          guard let batchDecodeFaultController else { return "ERR no_dependency" }
          let counts = batchDecodeFaultController.attemptSampleCounts(backend: backend)
          return "OK " + counts.map { (n: Int) in String(n) }.joined(separator: ",")
        }
        // #1707 Phase 3 (§11.1): arm the NEXT crash-recovery Keychain read to
        // fail with the given OSStatus (may be negative — every documented
        // Security-framework status is).
        if let raw = parseStringArgCommand(cmd, prefix: "force_recovery_key_fault("),
          let status = Int32(raw)
        {
          DebugRecoveryKeyFaultController.shared.arm(status: status)
          return "OK"
        }
        return "ERR unknown_command"
      }
    }

    /// Parse `force_zero_fill(<mode>,<N>,<trialID>)` into a `DebugZeroFillArm`.
    /// Returns nil if the command is not this shape or any field is invalid — the
    /// caller then falls through to `ERR unknown_command`. Only the first two commas
    /// split (`maxSplits: 2`), so trialID is the final unsplit field and may itself
    /// contain commas; it must be non-empty.
    private func parseZeroFillArm(_ cmd: String) -> DebugZeroFillArm? {
      let prefix = "force_zero_fill("
      guard cmd.hasPrefix(prefix), cmd.hasSuffix(")") else { return nil }
      let inner = cmd.dropFirst(prefix.count).dropLast()
      let parts = inner.split(separator: ",", maxSplits: 2, omittingEmptySubsequences: false)
      guard parts.count == 3 else { return nil }
      guard let mode = DebugZeroFillArm.Mode(rawValue: String(parts[0])) else { return nil }
      guard let n = Int(parts[1]) else { return nil }
      let trialID = String(parts[2])
      guard !trialID.isEmpty else { return nil }
      return DebugZeroFillArm(mode: mode, n: n, trialID: trialID)
    }

    /// Parse `<prefix><arg>)` into the single string argument. Returns nil when the
    /// command is not this shape or the argument is empty.
    /// A stall length the fault commands accept: 1 to 30 seconds.
    static func stallSeconds(_ arg: String) -> Double? {
      guard let seconds = Double(arg), seconds.isFinite, seconds >= 1, seconds <= 30 else {
        return nil
      }
      return seconds
    }

    /// `unit:open`, `unit:retire` or `unit:read:<name>`, where `<name>` is a read the lane
    /// actually runs (the reporting table is the list). Anything else is nil (refused).
    static func audioUnitStallOperation(_ selector: String) -> AudioUnitLane.Operation? {
      switch selector {
      case "unit:open": return .open
      case "unit:retire": return .retire
      default:
        let prefix = "unit:read:"
        guard selector.hasPrefix(prefix) else { return nil }
        let name = String(selector.dropFirst(prefix.count))
        guard AudioUnitLaneReporting.readForOperation[name] == .microphoneProbe else { return nil }
        return .read(name)
      }
    }

    private func parseStringArgCommand(_ cmd: String, prefix: String) -> String? {
      guard cmd.hasPrefix(prefix), cmd.hasSuffix(")") else { return nil }
      let inner = String(cmd.dropFirst(prefix.count).dropLast())
      return inner.isEmpty ? nil : inner
    }

    /// #1755 chunk 6: parse `<prefix><first>,<second>)` — two non-empty
    /// comma-separated strings, no nesting, no configurability.
    private func parseTwoStringArgCommand(
      _ cmd: String, prefix: String
    ) -> (String, String)? {
      guard cmd.hasPrefix(prefix), cmd.hasSuffix(")") else { return nil }
      let inner = cmd.dropFirst(prefix.count).dropLast()
      let parts = inner.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
      return (String(parts[0]), String(parts[1]))
    }

    /// #1707 Phase 2: parse `<prefix><backend>)` — `<backend>` is
    /// `ASRBackendType`'s raw value (`parakeet` or `whisper`; the legacy `whisperKit` still parses).
    private func parseBackendArgCommand(_ cmd: String, prefix: String) -> ASRBackendType? {
      guard let raw = parseStringArgCommand(cmd, prefix: prefix) else { return nil }
      return ASRBackendType(rawValue: raw)
    }

    /// #1707 Phase 2: parse `<prefix><backend>,<trialID>)`. Only the first
    /// comma splits, so `trialID` is the final unsplit field and may itself
    /// contain commas; it must be non-empty.
    private func parseBackendAndTrialArgCommand(
      _ cmd: String, prefix: String
    ) -> (backend: ASRBackendType, trialID: String)? {
      guard cmd.hasPrefix(prefix), cmd.hasSuffix(")") else { return nil }
      let inner = cmd.dropFirst(prefix.count).dropLast()
      let parts = inner.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
      guard parts.count == 2, let backend = ASRBackendType(rawValue: String(parts[0])) else {
        return nil
      }
      let trialID = String(parts[1])
      guard !trialID.isEmpty else { return nil }
      return (backend, trialID)
    }

    /// #1707 Phase 2: broken into intermediate statements — a single chained
    /// string-interpolation expression here made the type checker time out.
    private static func formatBatchDecodeFaultQueryReply(
      _ r: BatchDecodeFaultQueryResult
    ) -> String {
      let kernelRetryStarted =
        r.kernelRetryStartedAtEpochSec.map { (v: Double) in String(v) } ?? "nil"
      let kernelTimeoutFired =
        r.kernelRetryTimeoutFiredAtEpochSec.map { (v: Double) in String(v) } ?? "nil"
      let heldEntry = r.heldDecodeEntryEpochSec.map { (v: Double) in String(v) } ?? "nil"
      let heldCompletion = r.heldDecodeCompletionEpochSec.map { (v: Double) in String(v) } ?? "nil"
      let newSessionEntry = r.newSessionEntryEpochSec.map { (v: Double) in String(v) } ?? "nil"
      let newSessionCompletion =
        r.newSessionCompletionEpochSec.map { (v: Double) in String(v) } ?? "nil"
      var reply = "OK kernel_retry_started=\(kernelRetryStarted) "
      reply += "kernel_timeout_fired=\(kernelTimeoutFired) "
      reply += "held_entry=\(heldEntry) "
      reply += "held_completion=\(heldCompletion) "
      reply += "new_session_entry=\(newSessionEntry) "
      reply += "new_session_completion=\(newSessionCompletion)"
      return reply
    }

    // MARK: - Token file management

    private func writeTokenFile() throws {
      let dir = tokenPath.deletingLastPathComponent()
      try FileManager.default.createDirectory(
        at: dir, withIntermediateDirectories: true, attributes: nil)
      // Atomic write so partial token can never be observed by harness reader.
      try token.data(using: .utf8)?.write(to: tokenPath, options: [.atomic])
      // Tighten permissions to 0600 — owner read/write only.
      try FileManager.default.setAttributes(
        [.posixPermissions: NSNumber(value: Int16(0o600))], ofItemAtPath: tokenPath.path)
    }

    private static func tokenURL(pid: Int32) -> URL {
      let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs", isDirectory: true)
        .appendingPathComponent("EnviousWispr", isDirectory: true)
      return logs.appendingPathComponent("fault-token-\(pid)")
    }

    private static func generateToken() -> String {
      var bytes = [UInt8](repeating: 0, count: 32)
      let result = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
      precondition(result == errSecSuccess, "SecRandomCopyBytes failed in DebugFaultEndpoint")
      return bytes.map { String(format: "%02x", $0) }.joined()
    }
  }

#endif
