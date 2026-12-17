#if DEBUG
  import EnviousWisprASR
  import EnviousWisprCore
  import EnviousWisprPipeline
  import EnviousWisprServices
  import Foundation
  import Testing

  @testable import EnviousWisprAppKit

  /// #2885 — the DEBUG-only door through which Live UAT hands a running dev build a file.
  ///
  /// Harness Contract: the door is the instrument Live UAT reads a verdict through. When
  /// this fails, a UAT run reports the wrong instance's row, waits on a file the user
  /// replaced, or reads a refusal as an acceptance; no user sees any of it.
  @Suite(.tags(.harnessContract, .localParallel))
  @MainActor
  struct DebugImportDoorTests {
    /// Replies the door posted, in order, plus a deadline-bounded wait for one with a
    /// given status. The signal is the SUBJECT's own reply; the deadline only turns a
    /// missing reply into a failure.
    @MainActor
    final class ReplySink {
      private(set) var replies: [[String: String]] = []

      func post(_ fields: [String: String]) { replies.append(fields) }

      /// The first reply with `status` at or after index `after`, waiting for it if it has
      /// not landed yet. `after` lets a test ask for the SECOND finished reply.
      ///
      /// The wait is the shared file-import settle (`FileImportSettle.swift`), deadline
      /// bounded: a reply that never comes is a FAILED row naming the statuses that did
      /// arrive, never a hung lane (the first version of this suite hung the lane for 40
      /// minutes on exactly that defect).
      func reply(withStatus status: String, after: Int = 0) async -> [String: String] {
        let landed = await settleUntilObserved {
          self.replies.dropFirst(after).contains { $0["status"] == status }
        }
        if landed, let found = replies.dropFirst(after).first(where: { $0["status"] == status }) {
          return found
        }
        return ["status": "NO \(status) REPLY WITHIN THE DEADLINE; got \(statuses())"]
      }

      func statuses() -> [String] { replies.map { $0["status"] ?? "" } }
    }

    /// The rows the fixture's History holds.
    @MainActor
    final class DoorHistory {
      var rows: [UUID: Transcript] = [:]
    }

    @MainActor
    final class SavedRows {
      var rows: [Transcript] = []
      /// Raw saves that reached the store closure, held or not.
      var saveArrivals = 0
      /// What the coordinator reported once it applied a raw save's outcome.
      var settled: [Bool] = []
    }

    /// A decode or transcribe the test holds closed until it chooses to open it.
    actor ManualGate {
      private var isOpen = false
      private var waiters: [CheckedContinuation<Void, Never>] = []
      private(set) var arrivals = 0

      func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters = []
      }

      func pass() async {
        arrivals += 1
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
      }
    }

    nonisolated private static func decoded(seconds: Double) -> AudioFileDecoder.Decoded {
      AudioFileDecoder.Decoded(
        samples: Array(repeating: 0.1, count: Int(seconds * 16_000)),
        seconds: seconds, byteCount: Int64(seconds * 32_000), codec: "AAC",
        sampleRate: 44_100, channelCount: 1)
    }

    private static let pid: Int32 = 4242
    private static let path = "/tmp/door-recording.m4a"

    private func makeCoordinator(
      decodeGate: ManualGate? = nil,
      transcribeGate: ManualGate? = nil,
      transcribedText: String = "one two three",
      engineAdmission: EngineAdmissionAccess = .live(lease: EngineLease(), as: .fileImport),
      saveToHistory: @escaping @MainActor (Transcript) async throws -> Void = { _ in },
      updateHistoryRow: @escaping @MainActor (Transcript) async throws -> Bool = { _ in true },
      mergeSpeakerFields:
        @escaping @MainActor (UUID, UUID?, TranscriptSpeakerAnalysis, [Turn]?) async throws -> Bool = {
          _, _, _, _ in true
        },
      polisherStarts: Bool = true,
      cleanedPrefix: String = "",
      onEngineReleased: @escaping @MainActor () -> Void = {}
    ) -> FileImportCoordinator {
      let history = DoorHistory()
      return FileImportCoordinator(
        decode: { _ in
          if let decodeGate { await decodeGate.pass() }
          return Self.decoded(seconds: 1.0)
        },
        transcribe: { _, _, _, _ in
          if let transcribeGate { await transcribeGate.pass() }
          return ASRResult(
            text: transcribedText, language: "en", duration: 0, processingTime: 0,
            backendType: .parakeet, wordTimings: nil, wordTimingCoverage: nil)
        },
        engineAdmission: engineAdmission,
        onEngineReleased: onEngineReleased,
        beginRun: { _ in
          FileImportCoordinator.RunConfiguration(
            polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
            ollamaModel: nil, polishModel: "eg-1", backendType: .parakeet)
        },
        prepareLocalPolish: { _ in polisherStarts },
        // History's current rows, as the real store would hold them after each write, so
        // the coordinator's saved answer reads a row rather than a remembered write.
        saveToHistory: { row in
          try await saveToHistory(row)
          history.rows[row.id] = row
        },
        updateHistoryRow: { row in
          guard try await updateHistoryRow(row) else { return false }
          history.rows[row.id] = row
          return true
        },
        mergeSpeakerFields: mergeSpeakerFields,
        currentHistoryRow: { history.rows[$0] },
        historyRowExists: { _ in true },
        processParts: serialFileImportTestProcessor { part, _ in
          FileImportRunner.PartOutcome(text: part, polishedText: cleanedPrefix + part)
        })
    }

    /// The injected polish gate. `gate`, when set, holds the probe open the way a daemon
    /// check would, so a test can act on the coordinator WHILE the door is waiting on it.
    @MainActor
    final class ReadinessBox {
      var value: FileImportPolishReadiness = .ready
      var gate: ManualGate?
      var probes = 0
    }

    private func makeDoor(
      _ coordinator: FileImportCoordinator, sink: ReplySink,
      readiness: ReadinessBox = ReadinessBox()
    ) -> DebugImportDoor {
      DebugImportDoor(
        coordinator: coordinator,
        polishReadiness: {
          readiness.probes += 1
          if let gate = readiness.gate { await gate.pass() }
          return readiness.value
        },
        pid: Self.pid, pollInterval: .milliseconds(1), post: { sink.post($0) })
    }

    private func transcribeRequest(
      _ door: DebugImportDoor, request: String = UUID().uuidString, launch: String? = nil,
      extra: [String: String] = [:]
    ) -> [String: String] {
      var info = [
        "kind": "transcribe", "pid": String(Self.pid), "request": request,
        "launch": launch ?? door.launchID.uuidString, "path": Self.path,
      ]
      for (k, v) in extra { info[k] = v }
      return info
    }

    @Test("a request naming another PID gets no reply at all, not even a refusal")
    func otherPIDIsIgnored() async {
      let sink = ReplySink()
      let door = makeDoor(makeCoordinator(), sink: sink)
      door.handle(["kind": "discover", "pid": "1", "request": UUID().uuidString])
      var info = transcribeRequest(door)
      info["pid"] = "1"
      door.handle(info)
      // A positive control on the same door, so an empty sink cannot mean "nothing runs".
      door.handle(["kind": "discover", "pid": String(Self.pid), "request": "mine"])
      let mine = await sink.reply(withStatus: "alive")
      #expect(mine["request"] == "mine")
      #expect(sink.replies.count == 1)
    }

    @Test("discover answers with the per-launch id and whether work would be accepted")
    func discoverReportsLaunchAndAcceptance() async {
      let sink = ReplySink()
      let door = makeDoor(makeCoordinator(), sink: sink)
      door.handle(["kind": "discover", "pid": String(Self.pid), "request": "r1"])
      let reply = await sink.reply(withStatus: "alive")
      #expect(reply["launch"] == door.launchID.uuidString)
      #expect(reply["acceptance"] == "accept")
      #expect(reply["polish"] == nil, "discover answers at once and never waits on a probe")
      #expect(reply["pid"] == String(Self.pid))
      #expect(reply["request"] == "r1")
      #expect(reply["executable"]?.isEmpty == false, "the answering process names its build")
    }

    @Test(
      "a transcribe carrying the wrong launch id, a repeated request id, or a bad timeout is refused before any file is chosen"
    )
    func malformedAndWrongLaunchAreRefusedWithoutChoosing() {
      let sink = ReplySink()
      let coordinator = makeCoordinator()
      let door = makeDoor(coordinator, sink: sink)
      door.handle(transcribeRequest(door, launch: UUID().uuidString))
      #expect(sink.statuses() == ["wrongLaunch"])
      let id = UUID().uuidString
      door.handle(transcribeRequest(door, request: id, extra: ["timeout": "nan"]))
      #expect(sink.statuses().last == "malformed")
      door.handle(transcribeRequest(door, request: id))
      #expect(sink.statuses().last == "duplicate")
      door.handle(transcribeRequest(door, extra: ["path": "relative.m4a"]))
      #expect(sink.statuses().last == "malformed")
      #expect(coordinator.state == .idle, "no refusal may have reached choose(url:)")
    }

    @Test("a chosen file stays on Upload for the caller to drive, and starts nothing (#5414)")
    func chooseLeavesTheFileOnUpload() async {
      let sink = ReplySink()
      let coordinator = makeCoordinator()
      let door = makeDoor(coordinator, sink: sink)
      door.handle(transcribeRequest(door, extra: ["kind": "choose"]))
      let reply = await sink.reply(withStatus: "chosen")
      #expect(reply["history"] == nil)
      #expect(coordinator.step == .upload && coordinator.isReadyToRun)
      #expect(door.acceptance() != nil, "the file in hand keeps the next request out")
    }

    @Test(
      "an accepted file runs the wizard's own steps to Done and the reply names the row it saved")
    func acceptedFileRunsToFinishedWithARow() async throws {
      let sink = ReplySink()
      let saved = SavedRows()
      let coordinator = makeCoordinator(saveToHistory: { saved.rows.append($0) })
      let door = makeDoor(coordinator, sink: sink)
      door.handle(transcribeRequest(door))
      let accepted = await sink.reply(withStatus: "accepted")
      #expect(accepted["launch"] == door.launchID.uuidString)
      let finished = await sink.reply(withStatus: "finished")
      #expect(coordinator.step == .done)
      #expect(coordinator.state == .finished)
      #expect(finished["saved"] == "true")
      #expect(finished["polisher"] == "eg-1")
      // `#require`, not optional equality: `nil == nil` would pass with no row at all.
      let row = try #require(saved.rows.first)
      let history = try #require(finished["history"])
      #expect(history == row.id.uuidString)
      #expect(coordinator.historyID == row.id)
      #expect(sink.statuses() == ["accepted", "finished"])
    }

    @Test("a run whose save failed still finishes, and the reply says the row was not saved")
    func failedSaveIsReportedSeparatelyFromFinished() async {
      struct SaveError: Error {}
      let sink = ReplySink()
      let coordinator = makeCoordinator(saveToHistory: { _ in throw SaveError() })
      let door = makeDoor(coordinator, sink: sink)
      door.handle(transcribeRequest(door))
      let finished = await sink.reply(withStatus: "finished")
      #expect(finished["saved"] == "false")
      #expect(coordinator.historySaveFailure != nil)
      // The words exist only on screen now; a second request must not discard them.
      door.handle(transcribeRequest(door))
      #expect(sink.replies.last?["status"] == "busy")
      #expect(sink.replies.last?["reason"] == "unsavedDocument")
      #expect(coordinator.hasDocument)
    }

    @Test(
      "a second request during a run is refused as busy, and a user's file in hand is never replaced"
    )
    func busyWhileRunningAndWhileAFileIsInHand() async {
      let sink = ReplySink()
      let gate = ManualGate()
      let coordinator = makeCoordinator(transcribeGate: gate)
      let door = makeDoor(coordinator, sink: sink)
      door.handle(transcribeRequest(door))
      _ = await sink.reply(withStatus: "accepted")
      // Immediately after acceptance the reservation refuses (`requestInFlight`). This
      // row is about the RUN refusing, so wait until the transcribe fake is holding it.
      let running = await settleUntilObserved { coordinator.isRunning }
      #expect(running)
      door.handle(transcribeRequest(door))
      let busy = await sink.reply(withStatus: "busy")
      #expect(busy["reason"] == "requestInFlight", "the reservation is checked first")
      await gate.open()
      let finished = await sink.reply(withStatus: "finished")
      #expect(finished["status"] == "finished")

      // A run the USER started from the screen, with no door request in flight: the
      // running rule itself refuses.
      let screenGate = ManualGate()
      let screen = makeCoordinator(transcribeGate: screenGate)
      let screenSink = ReplySink()
      let screenDoor = makeDoor(screen, sink: screenSink)
      screen.choose(url: URL(fileURLWithPath: "/tmp/users-own.m4a"))
      let screenReady = await settleUntilObserved {
        if case .ready = screen.state { return true } else { return false }
      }
      #expect(screenReady)
      for _ in 0..<4 { screen.advance() }
      let screenRunning = await settleUntilObserved { screen.isRunning }
      #expect(screenRunning)
      screenDoor.handle(transcribeRequest(screenDoor))
      #expect(screenSink.replies.first?["status"] == "busy")
      #expect(screenSink.replies.first?["reason"] == "running")
      await screenGate.open()
      let screenDone = await settleUntilObserved { screen.state == .finished }
      #expect(screenDone)

      // The user picks a file on screen and has not pressed Start: the door must not
      // clobber it, because a second `choose(url:)` would silently supersede the decode.
      let idle = makeCoordinator()
      let idleSink = ReplySink()
      let idleDoor = makeDoor(idle, sink: idleSink)
      idle.choose(url: URL(fileURLWithPath: "/tmp/users-own.m4a"))
      let ready = await settleUntilObserved {
        if case .ready = idle.state { return true } else { return false }
      }
      #expect(ready)
      idleDoor.handle(transcribeRequest(idleDoor))
      #expect(idleSink.replies.first?["status"] == "busy")
      #expect(idleSink.replies.first?["reason"] == "fileInHand")
      #expect(idle.file?.name == "users-own.m4a")
    }

    @Test(
      "a user replacing the file during the door's decode makes the door stand down without claiming that import's row"
    )
    func replacedDuringDecodeIsSuperseded() async {
      let sink = ReplySink()
      let gate = ManualGate()
      let coordinator = makeCoordinator(decodeGate: gate)
      let door = makeDoor(coordinator, sink: sink)
      door.handle(transcribeRequest(door))
      _ = await sink.reply(withStatus: "accepted")
      // The user's own pick, before the door's decode returns.
      coordinator.choose(url: URL(fileURLWithPath: "/tmp/users-own.m4a"))
      // The user's file becomes READY while the door is still walking. This ordering is
      // the binding one: with the walk's generation guard loosened, a `.ready` coordinator
      // under the user's generation is what the door would advance and Start (night
      // battery 2026-09-14, #2886 row 5 survived while the file was still `.reading`,
      // because `advance()` on a reading coordinator is refused and the outer guard still
      // reported `superseded`).
      await gate.open()
      let ready = await settleUntilObserved {
        if case .ready = coordinator.state { return true } else { return false }
      }
      #expect(ready)
      let superseded = await sink.reply(withStatus: "superseded")
      #expect(superseded["status"] == "superseded", "\(superseded)")
      #expect(superseded["history"] == nil)
      #expect(superseded["saved"] == nil)
      // The user's import is untouched by the door standing down.
      #expect(coordinator.file?.name == "users-own.m4a")
      #expect(coordinator.step == .upload, "the door advanced or started the user's file")
      // And the door is free again.
      let before = sink.replies.count
      door.handle(["kind": "discover", "pid": String(Self.pid), "request": "r2"])
      let alive = await sink.reply(withStatus: "alive", after: before)
      #expect(alive["acceptance"] == "fileInHand")
    }

    @Test(
      "a file the user can Try again after an engine refusal is protected exactly like a file in hand; a refusal about the file is not"
    )
    func retryableScreenFileIsProtected() async throws {
      // The engine is held by dictation, so the user's Start is refused for an ENGINE
      // reason and the decoded audio stays in hand (`canRetry`).
      let lease = EngineLease()
      guard case .granted(let token) = lease.admit(.dictation) else {
        Issue.record("the fixture must hold the engine")
        return
      }
      defer { lease.release(token) }
      let held = makeCoordinator(engineAdmission: .live(lease: lease, as: .fileImport))
      let sink = ReplySink()
      let door = makeDoor(held, sink: sink)
      held.choose(url: URL(fileURLWithPath: "/tmp/users-own.m4a"))
      let ready = await settleUntilObserved { held.isReadyToRun }
      try #require(ready)
      for _ in 0..<4 { held.advance() }
      try #require(held.canRetry)
      let generation = held.generation
      door.handle(transcribeRequest(door))
      #expect(sink.replies.last?["status"] == "busy")
      #expect(sink.replies.last?["reason"] == "fileInHand")
      #expect(held.generation == generation, "the user's decoded audio was not replaced")
      #expect(held.file?.name == "users-own.m4a")

      // A refusal about the FILE leaves nothing to protect: the door takes over, and its
      // refused reply names no polisher (the previous run's would otherwise leak) and no row.
      // History holds the earlier import, so the door sees it saved and may replace it.
      let refusingHistory = DoorHistory()
      let refusing = FileImportCoordinator(
        decode: { url in
          if url.lastPathComponent == "door-recording.m4a" {
            throw AudioFileDecoder.Rejection.unreadable
          }
          return Self.decoded(seconds: 1.0)
        },
        transcribe: { _, _, _, _ in
          ASRResult(
            text: "one two three", language: "en", duration: 0, processingTime: 0,
            backendType: .parakeet, wordTimings: nil, wordTimingCoverage: nil)
        },
        engineAdmission: .live(lease: EngineLease(), as: .fileImport),
        beginRun: { _ in
          FileImportCoordinator.RunConfiguration(
            polishIsCloud: false, localPolishModel: nil, polishProvider: .egOne,
            ollamaModel: nil, polishModel: "eg-1", backendType: .parakeet)
        },
        saveToHistory: { refusingHistory.rows[$0.id] = $0 },
        updateHistoryRow: { row in
          refusingHistory.rows[row.id] = row
          return true
        },
        mergeSpeakerFields: { _, _, _, _ in true },
        currentHistoryRow: { refusingHistory.rows[$0] },
        historyRowExists: { _ in true },
        processParts: serialFileImportTestProcessor { part, _ in
          FileImportRunner.PartOutcome(text: part, polishedText: part)
        })
      let refusingSink = ReplySink()
      let refusingDoor = makeDoor(refusing, sink: refusingSink)
      // A completed import first, so `runConfiguration` holds a previous run's model.
      refusing.choose(url: URL(fileURLWithPath: "/tmp/earlier.m4a"))
      let earlierReady = await settleUntilObserved {
        if case .ready = refusing.state { return true } else { return false }
      }
      try #require(earlierReady)
      for _ in 0..<4 { refusing.advance() }
      let earlierDone = await settleUntilObserved { refusing.state == .finished }
      try #require(earlierDone)
      try #require(refusing.runConfiguration?.polishModel == "eg-1")
      refusingDoor.handle(transcribeRequest(refusingDoor))
      let refused = await refusingSink.reply(withStatus: "refused")
      #expect(refused["reason"] == "cannotRead")
      #expect(refused["polisher"] == nil, "a refusal before beginRun names no polisher")
      #expect(refused["history"] == nil)
      #expect(refused["saved"] == nil)
    }

    /// After Start, the walk's loop-top generation guard is the ONLY in-loop check: the
    /// post-probe guard belongs to the before-Start branch, and the reply-time check runs
    /// only once the walk has returned. `stop()` bumps the generation before it sets
    /// `.stopped`, and a replacement `choose(url:)` bumps it again, so the next poll must
    /// read `superseded` and the door must claim nothing from either run. Night battery
    /// 2026-09-14, #2886 row 5: no test drove this path, so loosening the guard survived.
    /// #4075 S1: the raw save is awaited, so the door must not report a finished run while
    /// that save still waits. The reply then carries the save's own result.
    @Test("a held raw save keeps the finished reply back until it settles, and the reply says how")
    func heldRawSaveDelaysTheFinishedReply() async throws {
      struct SaveError: Error {}
      for refuses in [false, true] {
        let sink = ReplySink()
        let saved = SavedRows()
        let gate = ManualGate()
        let coordinator = makeCoordinator(saveToHistory: { row in
          saved.saveArrivals += 1
          await gate.pass()
          if refuses { throw SaveError() }
          saved.rows.append(row)
        })
        let door = makeDoor(coordinator, sink: sink)
        do {
          door.handle(transcribeRequest(door))
          _ = await sink.reply(withStatus: "accepted")
          try #require(
            await settleUntilObserved { saved.saveArrivals == 1 }, "the raw save never arrived")
          #expect(coordinator.isRunning)
          #expect(sink.statuses() == ["accepted"], "a reply went out while the raw save waited")
          await gate.open()
          let finished = await sink.reply(withStatus: "finished")
          #expect(finished["saved"] == (refuses ? "false" : "true"))
          #expect(sink.statuses() == ["accepted", "finished"])
        } catch {
          await gate.open()
          throw error
        }
      }
    }

    /// #4075 S1: a Stop while the raw save waits is the user's, so the door claims nothing
    /// and says superseded at once; the old save still settles on its own.
    @Test("a Stop while the raw save waits reads superseded at once, and the old save still settles")
    func stopDuringHeldRawSaveIsSuperseded() async throws {
      let sink = ReplySink()
      let saved = SavedRows()
      let gate = ManualGate()
      var engineReleases = 0
      let coordinator = makeCoordinator(
        saveToHistory: { row in
          saved.saveArrivals += 1
          await gate.pass()
          saved.rows.append(row)
        },
        onEngineReleased: { engineReleases += 1 })
      coordinator.rawSaveDidSettleForTesting = { saved.settled.append($0) }
      let door = makeDoor(coordinator, sink: sink)
      do {
        door.handle(transcribeRequest(door))
        _ = await sink.reply(withStatus: "accepted")
        try #require(
          await settleUntilObserved { saved.saveArrivals == 1 }, "the raw save never arrived")
        coordinator.stop()
        let superseded = await sink.reply(withStatus: "superseded")
        #expect(superseded["status"] == "superseded", "\(superseded)")
        #expect(superseded["history"] == nil)
        #expect(superseded["saved"] == nil)
        #expect(saved.settled.isEmpty, "the door waited for the old save before answering")
        await gate.open()
        try #require(
          await settleUntilObserved { saved.settled.count == 1 }, "the old save never settled")
        try #require(
          await settleUntilObserved { engineReleases == 1 }, "the old run never ended")
        #expect(saved.settled == [true])
        #expect(sink.statuses().contains("finished") == false)
      } catch {
        await gate.open()
        throw error
      }
    }

    /// #4075 S1: the run's last History writes are awaited too. The door claims a finished
    /// or refused run only once they settle, and `saved` then reports how they ended.
    @Test("the door's finished or refused reply waits for the run's last History write")
    func claimedReplyWaitsForTheLastWrite() async throws {
      struct WriteError: Error {}
      // (polisher starts, the held write fails)
      for (polisherStarts, fails) in [(true, false), (true, true), (false, false), (false, true)] {
        let sink = ReplySink()
        let saved = SavedRows()
        let gate = ManualGate()
        let held: @MainActor () async throws -> Void = {
          saved.saveArrivals += 1
          await gate.pass()
          if fails { throw WriteError() }
        }
        let coordinator = makeCoordinator(
          saveToHistory: { saved.rows.append($0) },
          // A finished run's last write is the document update; a refused cleanup's is the
          // speaker write.
          updateHistoryRow: { _ in
            if polisherStarts { try await held() }
            return true
          },
          mergeSpeakerFields: { _, _, _, _ in
            if polisherStarts == false { try await held() }
            return true
          },
          polisherStarts: polisherStarts,
          // Cleaned words that differ from the raw ones, so a failed document update leaves
          // History short of what the screen shows.
          cleanedPrefix: "cleaned ")
        let door = makeDoor(coordinator, sink: sink)
        do {
          door.handle(transcribeRequest(door))
          _ = await sink.reply(withStatus: "accepted")
          try #require(
            await settleUntilObserved { saved.saveArrivals == 1 }, "the last write never arrived")
          #expect(coordinator.isSettlingRunPersistence)
          #expect(sink.statuses() == ["accepted"], "a reply went out while the last write waited")
          await gate.open()
          let status = polisherStarts ? "finished" : "refused"
          let reply = await sink.reply(withStatus: status)
          #expect(reply["status"] == status, "\(reply)")
          if polisherStarts {
            #expect(reply["saved"] == (fails ? "false" : "true"))
          } else {
            #expect(reply["history"] != nil)
            // A refused cleanup's required write is the speaker write; a failed one reads false.
            #expect(reply["saved"] == (fails ? "false" : "true"))
          }
        } catch {
          await gate.open()
          throw error
        }
      }
    }

    @Test("a Stop while the run's last write waits reads superseded at once, and that write settles")
    func stopDuringHeldLastWriteIsSuperseded() async throws {
      let sink = ReplySink()
      let saved = SavedRows()
      let gate = ManualGate()
      var updates = 0
      let coordinator = makeCoordinator(
        saveToHistory: { saved.rows.append($0) },
        updateHistoryRow: { _ in
          saved.saveArrivals += 1
          await gate.pass()
          updates += 1
          return true
        })
      let door = makeDoor(coordinator, sink: sink)
      do {
        door.handle(transcribeRequest(door))
        _ = await sink.reply(withStatus: "accepted")
        try #require(
          await settleUntilObserved { saved.saveArrivals == 1 }, "the last write never arrived")
        coordinator.stop()
        let superseded = await sink.reply(withStatus: "superseded")
        #expect(superseded["status"] == "superseded", "\(superseded)")
        #expect(superseded["history"] == nil)
        #expect(superseded["saved"] == nil)
        await gate.open()
        try #require(
          await settleUntilObserved { coordinator.isEngineHeld == false },
          "the stopped run never ended")
        #expect(updates >= 1, "the held write never settled")
        #expect(sink.statuses().contains("finished") == false)
      } catch {
        await gate.open()
        throw error
      }
    }

    @Test("a Stop after the door's own Start reads superseded on the next poll, with no history claimed")
    func stopAfterStartIsSuperseded() async {
      let sink = ReplySink()
      let gate = ManualGate()
      let coordinator = makeCoordinator(transcribeGate: gate)
      let door = makeDoor(coordinator, sink: sink)
      door.handle(transcribeRequest(door))
      _ = await sink.reply(withStatus: "accepted")
      let running = await settleUntilObserved { coordinator.isRunning }
      #expect(running)
      let generationAtStart = coordinator.generation

      coordinator.stop()
      #expect(coordinator.generation == generationAtStart + 1, "Stop bumps the generation")
      let superseded = await sink.reply(withStatus: "superseded")
      #expect(superseded["status"] == "superseded", "\(superseded)")
      #expect(superseded["history"] == nil)
      #expect(superseded["saved"] == nil)
      #expect(!sink.statuses().contains("finished"), "a stopped run was reported as this request's")
      await gate.open()
    }

    @Test("a replacement file chosen after the door's own Start is never claimed: superseded, and the user's file untouched")
    func replacementAfterStartIsSuperseded() async {
      let sink = ReplySink()
      let gate = ManualGate()
      let coordinator = makeCoordinator(transcribeGate: gate)
      let door = makeDoor(coordinator, sink: sink)
      door.handle(transcribeRequest(door))
      _ = await sink.reply(withStatus: "accepted")
      let running = await settleUntilObserved { coordinator.isRunning }
      #expect(running)

      // The coordinator refuses `choose(url:)` while running, so the user's replacement
      // arrives the only way it can after Start: Stop, then a new file. Two bumps.
      coordinator.stop()
      coordinator.choose(url: URL(fileURLWithPath: "/tmp/users-own.m4a"))
      let usersReady = await settleUntilObserved {
        if case .ready = coordinator.state { return true } else { return false }
      }
      #expect(usersReady)
      let superseded = await sink.reply(withStatus: "superseded")
      #expect(superseded["status"] == "superseded", "\(superseded)")
      #expect(superseded["history"] == nil)
      #expect(coordinator.file?.name == "users-own.m4a", "the door released the user's file")
      #expect(coordinator.step == .upload, "the door advanced or started the user's file")
      #expect(!sink.statuses().contains("finished"))
      await gate.open()
    }

    @Test("a refusal raised after Start names THIS run's polisher; one raised before Start names none")
    func polisherIsThisRunsOrAbsent() async {
      // No speech found is raised after `beginRun()`: the polisher belongs to this run.
      let silent = makeCoordinator(transcribedText: "")
      let sink = ReplySink()
      let door = makeDoor(silent, sink: sink)
      door.handle(transcribeRequest(door))
      let refused = await sink.reply(withStatus: "refused")
      #expect(refused["reason"] == "noSpeechFound")
      #expect(refused["polisher"] == "eg-1")
      #expect(refused["history"] == nil, "nothing was persisted")
    }

    @Test(
      "the screen's polish gate refuses the door too: before any file is chosen, and again before Start when it closes during the decode"
    )
    func polishReadinessGatesTheDoorLikeTheScreen() async {
      let readiness = ReadinessBox()
      readiness.value = .blocked(.needsSetup)
      let coordinator = makeCoordinator()
      let sink = ReplySink()
      let door = makeDoor(coordinator, sink: sink, readiness: readiness)
      door.handle(transcribeRequest(door))
      let refusedEarly = await sink.reply(withStatus: "refused")
      #expect(refusedEarly["reason"] == "polishNotReady")
      #expect(refusedEarly["block"] == "needsSetup")
      #expect(coordinator.state == .idle, "refused before choose(url:)")
      // The reservation is released with the refusal: the next request is not busy.
      let again = sink.replies.count
      door.handle(["kind": "discover", "pid": String(Self.pid), "request": "r2"])
      let alive2 = await sink.reply(withStatus: "alive", after: again)
      #expect(alive2["acceptance"] == "accept")

      // Open at the request, closed by the time the decode lands: refused before Start.
      let gate = ManualGate()
      let late = makeCoordinator(decodeGate: gate)
      let lateBox = ReadinessBox()
      let lateSink = ReplySink()
      let lateDoor = makeDoor(late, sink: lateSink, readiness: lateBox)
      lateDoor.handle(transcribeRequest(lateDoor))
      _ = await lateSink.reply(withStatus: "accepted")
      lateBox.value = .blocked(.unsavedKey)
      await gate.open()
      let refused = await lateSink.reply(withStatus: "refused")
      #expect(refused["reason"] == "polishNotReady:unsavedKey")
      #expect(late.step == .upload, "never advanced")
      #expect(refused["polisher"] == nil)
      // The door's own decoded file is released, so the door is free again rather than
      // blocked by a "file in hand" that is its own.
      #expect(late.file == nil)
      #expect(late.state == .idle)
      lateBox.value = .ready
      let count = lateSink.replies.count
      lateDoor.handle(["kind": "discover", "pid": String(Self.pid), "request": "r3"])
      let alive3 = await lateSink.reply(withStatus: "alive", after: count)
      #expect(alive3["acceptance"] == "accept")
    }

    @Test("the world can change while the door waits on a probe: a user's file, an uninstall, a spent deadline, and none of them reaches choose or Start")
    func probesDoNotOutliveTheirAssumptions() async {
      // A. The user picks a file while the INITIAL probe is open: the door must not choose
      // over it, and must say busy, not accepted.
      let box = ReadinessBox()
      box.gate = ManualGate()
      let coordinator = makeCoordinator()
      let sink = ReplySink()
      let door = makeDoor(coordinator, sink: sink, readiness: box)
      door.handle(transcribeRequest(door))
      let probing = await settleUntilObserved { box.probes == 1 }
      #expect(probing)
      coordinator.choose(url: URL(fileURLWithPath: "/tmp/users-own.m4a"))
      await box.gate!.open()
      let busy = await sink.reply(withStatus: "busy")
      #expect(busy["reason"] == "fileInHand")
      // `choose(url:)` reads the file in its own task, so the busy reply can land first (#4714):
      // wait for the user's file to be the selected one, as part B waits for its ready state.
      let usersFile = await settleUntilObserved { coordinator.file?.name == "users-own.m4a" }
      #expect(usersFile, "the user's file is the selected one")
      #expect(!sink.statuses().contains("accepted"))

      // B. The user picks a file while the PRE-START probe is open (the door's own file
      // decoded, the gate still answering): superseded, the user's file untouched, no Start.
      let box2 = ReadinessBox()
      let decodeGate = ManualGate()
      let c2 = makeCoordinator(decodeGate: decodeGate)
      let sink2 = ReplySink()
      let door2 = makeDoor(c2, sink: sink2, readiness: box2)
      door2.handle(transcribeRequest(door2))
      _ = await sink2.reply(withStatus: "accepted")
      box2.gate = ManualGate()  // arms the SECOND probe, the one before Start
      await decodeGate.open()
      let secondProbe = await settleUntilObserved { box2.probes == 2 }
      #expect(secondProbe)
      c2.choose(url: URL(fileURLWithPath: "/tmp/users-own.m4a"))
      // The decode gate is already open, so the user's file becomes READY before the probe
      // is released: the post-probe generation guard is the only thing between the door
      // and advancing this ready file (night battery 2026-09-14, #2886 row 13 survived
      // while the probe was released first and the file was still `.reading`).
      let usersReady = await settleUntilObserved {
        if case .ready = c2.state { return true } else { return false }
      }
      #expect(usersReady)
      await box2.gate!.open()
      let superseded = await sink2.reply(withStatus: "superseded")
      #expect(superseded["status"] == "superseded", "\(superseded)")
      #expect(superseded["history"] == nil)
      #expect(c2.file?.name == "users-own.m4a")
      #expect(c2.step == .upload, "never started")

      // C. Uninstall while the initial probe is open: no reply, no file chosen.
      let box3 = ReadinessBox()
      box3.gate = ManualGate()
      let c3 = makeCoordinator()
      let sink3 = ReplySink()
      let door3 = makeDoor(c3, sink: sink3, readiness: box3)
      door3.handle(transcribeRequest(door3))
      let probing3 = await settleUntilObserved { box3.probes == 1 }
      #expect(probing3)
      let pending = door3.uninstall()
      await box3.gate!.open()
      // The cancelled task's own completion, never a yield count: the "no reply" claim
      // is only meaningful once the task has run past its cancellation check.
      await pending?.value
      #expect(sink3.replies.isEmpty)
      #expect(c3.state == .idle)

      // D. The whole deadline spent on the initial probe: timeout, no file chosen, door free.
      let box4 = ReadinessBox()
      box4.gate = ManualGate()
      let c4 = makeCoordinator()
      let sink4 = ReplySink()
      let door4 = makeDoor(c4, sink: sink4, readiness: box4)
      door4.handle(transcribeRequest(door4, extra: ["timeout": "0.001"]))
      let probing4 = await settleUntilObserved { box4.probes == 1 }
      #expect(probing4)
      // settle: the deadline is 1 ms and must pass while the probe is held open
      try? await Task.sleep(for: .milliseconds(5))
      await box4.gate!.open()
      let timedOut = await sink4.reply(withStatus: "timeout")
      #expect(timedOut["reason"] == "probe")
      #expect(c4.state == .idle)
      let count4 = sink4.replies.count
      door4.handle(["kind": "discover", "pid": String(Self.pid), "request": "r4"])
      let alive4 = await sink4.reply(withStatus: "alive", after: count4)
      #expect(alive4["acceptance"] == "accept")
    }

    @Test("a watch that runs out before Start releases the door's own file, so the door is not blocked by itself")
    func timeoutBeforeStartReleasesOwnFile() async {
      let gate = ManualGate()
      let coordinator = makeCoordinator(decodeGate: gate)
      let sink = ReplySink()
      let door = makeDoor(coordinator, sink: sink)
      door.handle(transcribeRequest(door, extra: ["timeout": "0.02"]))
      _ = await sink.reply(withStatus: "accepted")
      let timedOut = await sink.reply(withStatus: "timeout")
      #expect(timedOut["history"] == nil)
      // The decode lands after the watch gave up; the file must not linger as "in hand".
      await gate.open()
      let released = await settleUntilObserved { coordinator.file == nil && coordinator.state == .idle }
      #expect(released)
      let count = sink.replies.count
      door.handle(["kind": "discover", "pid": String(Self.pid), "request": "r5"])
      let alive = await sink.reply(withStatus: "alive", after: count)
      #expect(alive["acceptance"] == "accept")
    }

    @Test("an engine refusal at the door's own Start releases the door's file instead of blocking the door with it")
    func engineRefusalAtStartReleasesOwnFile() async {
      // The lease is free when the request is accepted and taken by dictation while the
      // file decodes, so the door's own Start is refused for an ENGINE reason, which keeps
      // the audio in hand for the screen's Try again. The door has no Try again.
      let lease = EngineLease()
      let gate = ManualGate()
      let coordinator = makeCoordinator(
        decodeGate: gate, engineAdmission: .live(lease: lease, as: .fileImport))
      let sink = ReplySink()
      let door = makeDoor(coordinator, sink: sink)
      door.handle(transcribeRequest(door))
      _ = await sink.reply(withStatus: "accepted")
      guard case .granted(let token) = lease.admit(.dictation) else {
        Issue.record("the fixture must hold the engine")
        return
      }
      await gate.open()
      let refused = await sink.reply(withStatus: "refused")
      #expect(refused["reason"] == "engineBusy")
      #expect(coordinator.file == nil, "released: not a user's file to Try again")
      #expect(coordinator.state == .idle)
      lease.release(token)
      let count = sink.replies.count
      door.handle(["kind": "discover", "pid": String(Self.pid), "request": "r6"])
      let alive = await sink.reply(withStatus: "alive", after: count)
      #expect(alive["acceptance"] == "accept")
    }

    @Test("a gate still checking is waited out, not refused: the run starts once it settles")
    func checkingGateIsWaitedOut() async {
      let box = ReadinessBox()
      box.value = .blocked(.checking)
      let coordinator = makeCoordinator()
      let sink = ReplySink()
      let door = makeDoor(coordinator, sink: sink, readiness: box)
      door.handle(transcribeRequest(door))
      // Several probes answer `checking`; the door must keep asking, not refuse.
      let asked = await settleUntilObserved { box.probes >= 2 }
      #expect(asked)
      #expect(!sink.statuses().contains("refused"))
      box.value = .ready
      let finished = await sink.reply(withStatus: "finished")
      #expect(finished["saved"] == "true")
      #expect(sink.statuses() == ["accepted", "finished"])
    }

    @Test("a request after Done replaces the finished document exactly as the picker would")
    func acceptsAfterDone() async {
      let sink = ReplySink()
      let coordinator = makeCoordinator()
      let door = makeDoor(coordinator, sink: sink)
      door.handle(transcribeRequest(door))
      _ = await sink.reply(withStatus: "finished")
      let firstRow = coordinator.historyID
      let before = sink.replies.count
      door.handle(transcribeRequest(door))
      let second = await sink.reply(withStatus: "finished", after: before)
      #expect(sink.statuses() == ["accepted", "finished", "accepted", "finished"])
      #expect(second["history"] != nil)
      #expect(second["history"] != firstRow?.uuidString, "a different file is a different row")
    }
  }
#endif
