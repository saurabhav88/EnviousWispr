#if DEBUG
  import AVFoundation
  import EnviousWisprLocalPolish
  import Foundation
  import Testing
  import os

  @testable import EnviousWisprAppKit
  @testable import EnviousWisprCore
  @testable import EnviousWisprLLM
  @testable import EnviousWisprLivePreview
  @testable import EnviousWisprPostProcessing
  @testable import EnviousWisprServices
  @testable import EnviousWisprStorage

  /// #3972 C6a: when these fail, an agent's meeting command reports a meeting that never
  /// started, stops or deletes the wrong meeting, or reads back text it was not asked for. No
  /// customer sees the door; the UAT that proves EnviousMeet does.
  @MainActor
  @Suite("EnviousMeet dev-control commands", .tags(.harnessContract, .localParallel), .timeLimit(.minutes(1)))
  struct DevControlMeetingTests {
    @MainActor
    final class Rig {
      let harness: MeetingCoordinatorTests.Harness
      let history: MeetingHistoryPresentationTests.Rig
      var explained = true
      var pageShown = 0
      var setUp = true
      lazy var flow = MeetingStartFlow(
        dependencies: .init(
          isSetUp: { [unowned self] in setUp },
          captureCallSound: { [unowned self] in harness.callSound },
          isExplained: { [unowned self] in explained },
          markExplained: { [unowned self] in explained = true },
          canStart: { [unowned self] in harness.coordinator.phase == .idle },
          start: { [unowned self] entry, callSound, _ in
            await harness.coordinator.start(from: entry, captureCallSound: callSound)
          },
          microphoneNeedsAsking: { false },
          requestMicrophone: {},
          showMeetingPage: { [unowned self] in pageShown += 1 }))
      lazy var meetings = DevControlMeetings(
        sources: .init(
          coordinator: { [unowned self] in harness.coordinator },
          startFlow: { [unowned self] in flow },
          transcripts: { [unowned self] in history.coordinator }))
      let status = DevControlFixtures.StatusFake()
      let models = DevControlFixtures.ModelFake()
      lazy var dispatcher = DevControlDispatcher(
        settings: SettingsManager(
          defaults: TestDefaults.suite("ew.tests.3972.devControlMeetings.\(UUID().uuidString)")!),
        writeContext: DevControlSettings.WriteContext(
          modelCatalog: { DevControlSettings.ModelCatalog(provider: nil, models: []) },
          loadCachedModelCatalog: { _ in }, cloudModelList: { nil },
          connectedInputUIDs: { [] }, inputChannelCounts: { [:] },
          pillWordsCapability: { .available }),
        status: status.sources,
        history: DevControlFixtures.history([]),
        models: models.actions,
        dictation: DevControlFixtures.inertDictation(),
        credentials: DevControlFixtures.isolatedCredentials(),
        words: DevControlFixtures.unwrittenWords(), meetings: meetings)

      init() throws {
        harness = try MeetingCoordinatorTests.Harness()
        history = MeetingHistoryPresentationTests.Rig()
        history.coordinator.meetingPresenter.meetingInfo = { [unowned self] id in
          harness.coordinator.record(id: id).flatMap { MeetingHistoryInfo.paired(with: $0) }
        }
      }

      func call(_ name: String, _ args: [String: Any] = [:]) async -> DevControlDispatcher.Result {
        await dispatcher.handle(DevControlDispatcher.Command(rawValue: name), args: args)
      }
    }

    static func ok(_ result: DevControlDispatcher.Result) -> [String: Any]? {
      if case .ok(let payload, _) = result { return payload }
      return nil
    }

    static func code(_ result: DevControlDispatcher.Result) -> String? {
      if case .error(let code, _) = result { return code }
      return nil
    }

    @Test("every meeting command is routed, and refuses without its owners")
    func unwiredRefuses() async {
      let unwired = DevControlMeetings.unwired()
      let id = UUID().uuidString
      #expect(Self.code(await unwired.start(["entryPoint": "menu"])) == "notWired")
      #expect(Self.code(unwired.startImport(["audio": "/fixture.wav", "meetingID": id])) == "notWired")
      #expect(Self.code(unwired.importStatus(["meetingID": id])) == "notWired")
      #expect(Self.code(await unwired.stop(["meetingID": id])) == "notWired")
      #expect(Self.code(unwired.status([:])) == "notWired")
      #expect(Self.code(unwired.list([:])) == "notWired")
      #expect(Self.code(await unwired.get(["meetingID": id])) == "notWired")
      #expect(Self.code(await unwired.retry(["meetingID": id])) == "notWired")
      #expect(Self.code(await unwired.deleteAudio(["meetingID": id])) == "notWired")
      #expect(Self.code(await unwired.delete(["meetingID": id])) == "notWired")
      #expect(Self.code(await unwired.notesGet(["meetingID": id])) == "notWired")
      #expect(
        Self.code(await unwired.notesSet(["meetingID": id, "notes": "x"])) == "notWired")
      #expect(Self.code(await unwired.summaryGet(["meetingID": id])) == "notWired")
      #expect(Self.code(await unwired.summaryWrite(["meetingID": id])) == "notWired")
      #expect(Self.code(await unwired.live([:])) == "notWired")
      #expect(Self.code(await unwired.liveWordsStatus([:])) == "notWired")
      #expect(Self.code(await unwired.egOneSlots([:])) == "notWired")
      #expect(Self.code(unwired.noteAppsGet([:])) == "notWired")
      #expect(
        Self.code(await unwired.noteAppsSet(["app": "obsidian", "on": false])) == "notWired")
      #expect(Self.code(await unwired.noteAppsPlaces(["app": "notion"])) == "notWired")
      #expect(Self.code(await unwired.send(["meetingID": id, "app": "obsidian"])) == "notWired")
      #expect(Self.code(await unwired.sentGet(["meetingID": id])) == "notWired")
      #expect(
        Self.code(await unwired.sentAct(["meetingID": id, "app": "obsidian", "action": "undo"]))
          == "notWired")
      let meetingCommands = DevControlDispatcher.Command.allCases.filter {
        $0.rawValue.hasPrefix("meeting.")
      }
      #expect(meetingCommands.count == 23)
    }

    @Test("malformed arguments are refused before any owner is called")
    func argumentsRefused() async throws {
      let rig = try Rig()
      let id = UUID().uuidString
      let refusals: [(String, [String: Any])] = [
        ("meeting.start", [:]),
        ("meeting.start", ["entryPoint": "dock"]),
        ("meeting.start", ["entryPoint": "menu", "callSound": 1]),
        ("meeting.start", ["entryPoint": "menu", "extra": true]),
        ("meeting.start", ["entryPoint": "menu", "liveEngine": "dictation"]),
        ("meeting.start", ["entryPoint": "menu", "liveEngine": 1]),
        ("meeting.import", ["meetingID": id, "audio": "fixture.wav"]),
        ("meeting.import", ["meetingID": id, "audio": "/fixture.wav", "transcript": 9]),
        ("meeting.import", ["meetingID": id, "audio": "/fixture.wav", "extra": true]),
        ("meeting.import", ["meetingID": "bad-id", "audio": "/fixture.wav"]),
        ("meeting.importStatus", ["meetingID": "not-a-uuid"]),
        ("meeting.stop", ["meetingID": "not-a-uuid"]),
        ("meeting.stop", ["meetingID": id, "force": true]),
        ("meeting.status", ["x": 1]),
        ("meeting.list", ["limit": 0]),
        ("meeting.list", ["limit": DevControlMeetings.maxListLimit + 1]),
        ("meeting.list", ["limit": true]),
        ("meeting.list", ["limit": 2.5]),
        ("meeting.get", ["meetingID": id, "turnLimit": DevControlMeetings.maxTurnLimit + 1]),
        ("meeting.get", ["meetingID": id, "turnOffset": -1]),
        ("meeting.get", ["meetingID": id, "includeText": 1]),
        ("meeting.notes.get", ["meetingID": id, "x": 1]),
        ("meeting.notes.set", ["meetingID": id]),
        ("meeting.notes.set", ["meetingID": id, "notes": 3]),
        ("meeting.summary.get", ["meetingID": "nope"]),
        ("meeting.summary.write", ["meetingID": id, "replace": "yes"]),
        ("meeting.live", ["meetingID": id]),
        ("meeting.liveWordsStatus", ["x": 1]),
        ("meeting.import", ["meetingID": id, "audio": "/fixture.wav", "facts": "facts.json"]),
      ]
      for (name, args) in refusals {
        #expect(Self.code(await rig.call(name, args)) == "badArgs", "\(name) \(args)")
      }
      #expect(rig.harness.recorders.isEmpty, "no refused Start reached the recorder")
    }

    @Test("fixture import writes a ready meeting and its matching History row", arguments: [false, true])
    func importsFixture(providedTranscript: Bool) async throws {
      let rig = try Rig()
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: folder) }
      let audio = folder.appendingPathComponent("sample.wav")
      try Self.writeFixtureWAV(to: audio)
      var arguments: [String: Any] = ["audio": audio.path, "title": "Fixture meeting"]
      if providedTranscript {
        let turns = folder.appendingPathComponent("turns.json")
        try Data(
          """
          [{"speaker":"Ada","startMs":0,"endMs":120,"text":"Grüße 🤝"},
           {"speaker":"Ben","startMs":90,"endMs":180,"text":"Hello"}]
          """.utf8
        ).write(to: turns)
        arguments["transcript"] = turns.path
      }
      let fixture = try DevControlMeetingFixture(arguments)
      let id = UUID()
      rig.harness.wordLookups = WordCorrector.buildLookups(
        words: [CustomWord(canonical: "Howdy", aliases: ["Hello"])])
      rig.harness.jobBehavior = { _ in
        rig.harness.jobs.last?.isOwnModelResident = true
        #expect(rig.harness.coordinator.isFinalPassOwnModelResident(.parakeet))
        return MeetingCoordinatorTests.result()
      }
      var correctionCount = 0
      rig.harness.afterPlainSave = { _, _ in correctionCount += 1 }
      let record = try await rig.harness.coordinator.importFixture(fixture, meetingID: id)
      #expect(record.state == .ready)
      #expect(record.recordedDurationMs == 200)
      #expect(record.title == "Fixture meeting")
      let endedAt = try #require(record.endedAt)
      #expect(endedAt <= Date())
      #expect(try rig.harness.store.load(id: id) == record)
      let published = try #require(rig.harness.saved.last)
      #expect(published.id == record.transcriptID)
      #expect(record.committedTranscriptAttemptID != nil)
      #expect(published.meetingTranscriptGeneration == record.committedTranscriptGeneration)
      #expect(rig.harness.recorders.isEmpty)
      #expect(rig.harness.jobs.count == (providedTranscript ? 0 : 1))
      #expect(correctionCount == (providedTranscript ? 0 : 1))
      if providedTranscript {
        #expect(published.text == "Grüße 🤝\nHello")
        #expect(published.turns?.map(\.startMs) == [0, 90])
        #expect(published.turns?.map(\.endMs) == [120, 180])
        #expect(published.turns?.first?.originalTextRange == (0..<"Grüße 🤝".utf16.count))
        #expect(Set(published.speakerNames?.values.map { $0 } ?? []) == Set(["Ada", "Ben"]))
      }
    }

    static func writeFixtureWAV(to url: URL) throws {
      let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
      let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 3_200))
      buffer.frameLength = 3_200
      try #require(buffer.floatChannelData).pointee.update(repeating: 0, count: 3_200)
      let file = try AVAudioFile(forWriting: url, settings: format.settings)
      try file.write(from: buffer)
    }

    @Test("a missing fixture WAV leaves no meeting or staging directory")
    func missingFixtureAudio() async throws {
      let rig = try Rig()
      let id = UUID()
      let missing = rig.harness.root.appendingPathComponent("missing.wav")
      let fixture = try DevControlMeetingFixture(["audio": missing.path])
      do {
        _ = try await rig.harness.coordinator.importFixture(fixture, meetingID: id)
        Issue.record("the missing WAV was imported")
      } catch DevControlMeetingFixture.InputError.audio {
        #expect(rig.harness.coordinator.record(id: id) == nil)
        #expect(rig.harness.saved.isEmpty)
        let stage = rig.harness.root.appendingPathComponent(".fixture-\(id.uuidString)")
        #expect(!FileManager.default.fileExists(atPath: stage.path))
      }
    }

    @Test("failed fixture publication protects the durable receipt against a new pass")
    func fixturePublicationFailure() async throws {
      let rig = try Rig()
      let audio = rig.harness.root.appendingPathComponent("sample.wav")
      try Self.writeFixtureWAV(to: audio)
      let id = UUID()
      let fixture = try DevControlMeetingFixture(["audio": audio.path])
      rig.harness.saveError = CocoaError(.fileWriteNoPermission)
      do {
        _ = try await rig.harness.coordinator.importFixture(fixture, meetingID: id)
        Issue.record("a failed History save was reported as ready")
      } catch DevControlMeetingFixture.InputError.storage {
        #expect(!rig.harness.coordinator.canTranscribeAgain(id))
        if case .receipt(let receipt) = rig.harness.store.loadTranscriptReplacement(meeting: id) {
          #expect(receipt.meetingID == id)
        } else {
          Issue.record("the fixture's recoverable History receipt is missing")
        }
      }
    }

    @Test("fixture cleanup removes an abandoned stage and keeps a leased stage")
    func fixtureStagingRecovery() throws {
      let rig = try Rig()
      var abandoned = try Optional(rig.harness.store.fixtureStagingStore(for: UUID()))
      let abandonedRoot = try #require(abandoned?.store.root)
      abandoned = nil
      let active = try rig.harness.store.fixtureStagingStore(for: UUID())
      try rig.harness.store.removeAbandonedFixtureStaging()
      #expect(!FileManager.default.fileExists(atPath: abandonedRoot.path))
      #expect(FileManager.default.fileExists(atPath: active.store.root.path))
      try active.remove()
    }

    @Test("a fixture retry retains its ID and surfaces failed speech pieces")
    func fixtureRetryWithGaps() async throws {
      let rig = try Rig()
      let audio = rig.harness.root.appendingPathComponent("sample.wav")
      try Self.writeFixtureWAV(to: audio)
      let id = UUID()
      let arguments = ["meetingID": id.uuidString, "audio": audio.path]
      rig.harness.jobBehavior = { _ in MeetingCoordinatorTests.result(failedPieces: 1) }
      #expect(Self.ok(rig.meetings.startImport(arguments))?["meetingID"] as? String == id.uuidString)
      #expect(Self.ok(rig.meetings.startImport(arguments))?["meetingID"] as? String == id.uuidString)
      #expect(Self.code(rig.meetings.startImport(
        ["meetingID": id.uuidString, "audio": audio.path, "title": "Different request"])) == "badArgs")
      await MeetingCoordinatorTests.eventually("fixture with gaps reached its stored outcome") {
        rig.harness.coordinator.record(id: id)?.failureCode == "pieces_failed"
          && !rig.harness.coordinator.isWorkInFlight
      }
      #expect(rig.harness.jobs.count == 1)
      #expect(rig.harness.coordinator.record(id: id)?.failureCode == "pieces_failed")
    }

    @Test("start, status, stop: the reply names the meeting the owner actually started")
    func startStatusStop() async throws {
      let rig = try Rig()
      let started = try #require(Self.ok(await rig.call("meeting.start", ["entryPoint": "menu"])))
      #expect(started["outcome"] as? String == "recording")
      let meetingID = try #require(started["meetingID"] as? String)
      #expect(rig.harness.recorders.count == 1)

      let status = try #require(Self.ok(await rig.call("meeting.status")))
      let phase = try #require(status["phase"] as? [String: Any])
      #expect(phase["name"] as? String == "recording")
      #expect(phase["meetingID"] as? String == meetingID)

      let again = try #require(Self.ok(await rig.call("meeting.start", ["entryPoint": "history"])))
      #expect(again["outcome"] as? String == "notIdle")
      #expect(rig.harness.recorders.count == 1)

      let wrong = await rig.call("meeting.stop", ["meetingID": UUID().uuidString])
      #expect(Self.code(wrong) == "notRecording")
      #expect(rig.harness.recorders.first?.stopCalls == 0)

      let stopped = try #require(Self.ok(await rig.call("meeting.stop", ["meetingID": meetingID])))
      #expect(stopped["meetingID"] as? String == meetingID)
      #expect(rig.harness.recorders.first?.stopCalls == 1)
    }

    @Test("a call-sound Start that needs the explainer waits; the setting is never changed")
    func explainerWaits() async throws {
      let rig = try Rig()
      rig.explained = false
      let reply = try #require(
        Self.ok(await rig.call("meeting.start", ["entryPoint": "menu", "callSound": true])))
      #expect(reply["outcome"] as? String == "waitingForExplainer")
      #expect(rig.harness.recorders.isEmpty)
      #expect(rig.pageShown == 1)
      #expect(rig.harness.callSound == false, "the request's choice is not saved")
      let status = try #require(Self.ok(await rig.call("meeting.status")))
      #expect(status["pendingExplainer"] as? String == "menu")
    }

    @Test("list and get read back the saved meeting and its History row's turns")
    func listAndGet() async throws {
      let rig = try Rig()
      let coordinator = rig.harness.coordinator
      await coordinator.start(from: .menu)
      let meetingID = try #require(coordinator.meetings.first?.id)
      await coordinator.stop(reason: .user)
      await MeetingCoordinatorTests.livePassFinished(coordinator, meetingID)
      let saved = try #require(rig.harness.saved.first)
      try await rig.history.coordinator.saveAndShowDurably(saved)

      let list = try #require(Self.ok(await rig.call("meeting.list", ["limit": 1])))
      let rows = try #require(list["meetings"] as? [[String: Any]])
      #expect(rows.map { $0["meetingID"] as? String } == [meetingID.uuidString])
      #expect(list["total"] as? Int == 1)

      let get = try #require(
        Self.ok(await rig.call("meeting.get", ["meetingID": meetingID.uuidString])))
      let transcript = try #require(get["transcript"] as? [String: Any])
      #expect(transcript["rowID"] as? String == saved.id.uuidString)
      #expect(transcript["text"] == nil, "text only when asked for")
      let turns = try #require(transcript["turns"] as? [[String: Any]])
      #expect(turns.count == (saved.turns ?? []).count)
      let echo = Set(try #require(coordinator.record(id: meetingID)).echoTurnIDs)
      for turn in turns {
        let id = try #require(turn["id"] as? String)
        #expect(turn["echo"] as? Bool == echo.contains(id))
      }

      let withText = try #require(
        Self.ok(
          await rig.call(
            "meeting.get", ["meetingID": meetingID.uuidString, "includeText": true])))
      #expect((withText["transcript"] as? [String: Any])?["text"] as? String == saved.text)

      let paged = try #require(
        Self.ok(
          await rig.call(
            "meeting.get",
            ["meetingID": meetingID.uuidString, "turnOffset": turns.count, "turnLimit": 1])))
      #expect(((paged["transcript"] as? [String: Any])?["turns"] as? [Any])?.isEmpty == true)

      let missing = await rig.call("meeting.get", ["meetingID": UUID().uuidString])
      #expect(Self.code(missing) == "notFound")
    }

    @Test("delete audio and delete read the meeting back; a recording meeting is busy")
    func changesReadBack() async throws {
      let rig = try Rig()
      let coordinator = rig.harness.coordinator
      await coordinator.start(from: .menu)
      let meetingID = try #require(coordinator.meetings.first?.id).uuidString
      let busy = await rig.call("meeting.deleteAudio", ["meetingID": meetingID])
      #expect(Self.code(busy) == "busy")
      await coordinator.stop(reason: .user)
      // Ready is published a moment before the pass ends; the door refuses while it runs.
      await MeetingCoordinatorTests.eventually("ready") {
        coordinator.record(id: UUID(uuidString: meetingID)!)?.state == .ready
          && coordinator.processing == nil
      }

      let audio = try #require(
        Self.ok(await rig.call("meeting.deleteAudio", ["meetingID": meetingID])))
      #expect(audio["meetingID"] as? String == meetingID)
      #expect(coordinator.record(id: UUID(uuidString: meetingID)!)?.audioKept == false)
      let twice = await rig.call("meeting.deleteAudio", ["meetingID": meetingID])
      #expect(Self.code(twice) == "rejected")

      let deleted = try #require(
        Self.ok(await rig.call("meeting.delete", ["meetingID": meetingID])))
      #expect(deleted["deleted"] as? Bool == true)
      #expect(coordinator.record(id: UUID(uuidString: meetingID)!) == nil)
      let gone = await rig.call("meeting.delete", ["meetingID": meetingID])
      #expect(Self.code(gone) == "notFound")
    }

    /// A ready meeting with its History row, through the coordinator like a real meeting.
    static func readyMeeting(_ rig: Rig) async throws -> UUID {
      let coordinator = rig.harness.coordinator
      await coordinator.start(from: .menu)
      let meetingID = try #require(coordinator.meetings.first?.id)
      await coordinator.stop(reason: .user)
      // #4218: the History row is published after `.ready`; the pass ends after it.
      await MeetingCoordinatorTests.livePassFinished(coordinator, meetingID)
      return meetingID
    }

    @Test("retry of a stalled meeting: a failed save is refused, the next retry is accepted")
    func retryStalledMeeting() async throws {
      let rig = try Rig()
      let coordinator = rig.harness.coordinator
      // The inventory save (second processing write) fails: the meeting stays processing.
      let writes = OSAllocatedUnfairLock(initialState: 0)
      rig.harness.writeGate.failWrites { record in
        guard record.state == .processing else { return false }
        return writes.withLock {
          $0 += 1
          return $0 == 2
        }
      }
      await coordinator.start(from: .history)
      let meetingID = try #require(coordinator.meetings.first?.id)
      await coordinator.stop(reason: .user)
      await MeetingCoordinatorTests.eventually("stalled") {
        coordinator.processing == nil && !coordinator.hasFinalPassWork
          && coordinator.record(id: meetingID)?.state == .processing
      }
      // The queued save fails: refused, though the record still reads processing (#4008).
      rig.harness.writeGate.failNext(1)
      #expect(Self.code(await rig.call("meeting.retry", ["meetingID": meetingID.uuidString])) == "rejected")
      #expect(Self.ok(await rig.call("meeting.retry", ["meetingID": meetingID.uuidString])) != nil)
      await MeetingCoordinatorTests.eventually("ready") {
        coordinator.record(id: meetingID)?.state == .ready && coordinator.processing == nil
      }
      // Ready again, it is offered again.
      #expect(coordinator.canTranscribeAgain(meetingID))
    }

    @Test("notes set saves them now, and notes get reads back exactly what is on disk")
    func notesRoundTrip() async throws {
      let rig = try Rig()
      let meetingID = try await Self.readyMeeting(rig)
      let id = meetingID.uuidString
      let set = try #require(
        Self.ok(await rig.call("meeting.notes.set", ["meetingID": id, "notes": "Ask Priya"])))
      #expect(set["saved"] as? Bool == true)
      let onDisk = try rig.harness.store.loadDocuments(meeting: meetingID).notes
      #expect(onDisk == "Ask Priya", "saved before the reply")
      let get = try #require(Self.ok(await rig.call("meeting.notes.get", ["meetingID": id])))
      #expect(get["notes"] as? String == "Ask Priya")
      #expect(get["unsaved"] as? Bool == false)
      #expect(get["loadState"] as? String == "loaded")
      let missing = await rig.call("meeting.notes.get", ["meetingID": UUID().uuidString])
      #expect(Self.code(missing) == "notFound")
      let tooBig = String(repeating: "a", count: DevControlMeetings.maxTextBytes + 1)
      #expect(
        Self.code(await rig.call("meeting.notes.set", ["meetingID": id, "notes": tooBig]))
          == "tooLarge")
    }

    @Test("summary write starts the owner's attempt; get reports it; an edit needs replace")
    func summaryWriteAndGet() async throws {
      let rig = try Rig()
      let summaryRig = try MeetingSummaryOwnerTests.Rig()
      summaryRig.world.enabled = false  // no automatic summary: the command writes it
      let coordinator = rig.harness.coordinator
      coordinator.summaries = summaryRig.makeOwner(documents: coordinator.documents)
      let meetingID = try await Self.readyMeeting(rig)
      rig.history.coordinator.meetingPresenter.meetingInfo = { id in
        coordinator.record(id: id).flatMap { MeetingHistoryInfo.paired(with: $0) }
      }
      summaryRig.world.transcript = "You: ship it"
      let id = meetingID.uuidString

      let before = try #require(Self.ok(await rig.call("meeting.summary.get", ["meetingID": id])))
      #expect(before["summary"] is NSNull)
      #expect(before["writing"] as? Bool == false)

      let started = try #require(
        Self.ok(await rig.call("meeting.summary.write", ["meetingID": id])))
      #expect(started["outcome"] as? String == "started")
      await MeetingCoordinatorTests.eventually("written") { summaryRig.world.finished.count == 1 }
      let after = try #require(Self.ok(await rig.call("meeting.summary.get", ["meetingID": id])))
      #expect(after["summary"] as? String == summaryRig.world.answer)
      #expect(after["origin"] as? String == "generated")
      #expect(after["outOfDate"] as? Bool == false)

      // The user's own summary is replaced only when asked.
      coordinator.documents.setSummary(meetingID, "My own words")
      #expect(await coordinator.documents.flushSummary(meetingID))
      let asks = try #require(Self.ok(await rig.call("meeting.summary.write", ["meetingID": id])))
      #expect(asks["outcome"] as? String == "needsConfirmation")
      #expect(summaryRig.world.finished.count == 1, "nothing started")
      let replaced = try #require(
        Self.ok(await rig.call("meeting.summary.write", ["meetingID": id, "replace": true])))
      #expect(replaced["outcome"] as? String == "started")
      await MeetingCoordinatorTests.eventually("rewritten") { summaryRig.world.finished.count == 2 }
      let final = try #require(Self.ok(await rig.call("meeting.summary.get", ["meetingID": id])))
      #expect(final["summary"] as? String == summaryRig.world.answer)

      // With no provider nothing starts.
      summaryRig.world.provider = .none
      let refused = await rig.call("meeting.summary.write", ["meetingID": id])
      #expect(Self.code(refused) == "rejected")
      #expect(summaryRig.world.finished.count == 2)
    }

    @Test("meeting.egOneSlots maps the slot reader's answer, takes no arguments, and refuses unwired (#4319)")
    func egOneSlots() async throws {
      let snapshot = EGOneSlotSnapshot(
        launchGeneration: 3,
        slots: [
          .init(id: 0, isProcessing: false, taskID: nil, decodedTokens: nil, remainingTokens: nil),
          .init(id: 1, isProcessing: true, taskID: 7, decodedTokens: 399, remainingTokens: 1101),
        ])
      var answer = EGOneSlotObservation.observed(snapshot)
      let meetings = DevControlMeetings(
        sources: .init(
          coordinator: { nil }, startFlow: { nil }, transcripts: { nil },
          egOneSlots: { answer }))
      let reply = try #require(Self.ok(await meetings.egOneSlots([:])))
      #expect(reply["state"] as? String == "observed")
      #expect(reply["launchGeneration"] as? Int == 3)
      let slots = try #require(reply["slots"] as? [[String: Any]])
      #expect(slots.count == 2)
      #expect(slots[1]["isProcessing"] as? Bool == true)
      #expect(slots[1]["decodedTokens"] as? Int == 399)
      #expect(slots[0]["taskID"] is NSNull)
      #expect(Set(slots[1].keys) == ["id", "isProcessing", "taskID", "decodedTokens", "remainingTokens"])
      answer = .unavailable
      #expect(Self.ok(await meetings.egOneSlots([:]))?["state"] as? String == "unavailable")
      answer = .httpStatus(500)
      #expect(Self.ok(await meetings.egOneSlots([:]))?["status"] as? Int == 500)
      #expect(Self.code(await meetings.egOneSlots(["port": 1])) == "badArgs")
      let unwired = DevControlMeetings.unwired()
      #expect(Self.code(await unwired.egOneSlots([:])) == "notWired")
    }

    @Test("live is null with nothing recording, and reads the live words while one records")
    func live() async throws {
      let rig = try Rig()
      let idle = try #require(Self.ok(await rig.call("meeting.live")))
      #expect(idle["live"] is NSNull)

      let world = MeetingLiveWordsTests.World()
      world.apple = .ready(world.appleCandidate())
      let live = try MeetingLiveWordsIntegrationTests.Rig(world: world, callSound: false)
      let meetings = DevControlMeetings(
        sources: .init(coordinator: { live.coordinator }, startFlow: { nil }, transcripts: { nil }))
      await live.coordinator.start(from: .menu)
      let meetingID = try #require(live.coordinator.meetings.first?.id)
      await MeetingLiveWordsTests.until("mic running", live.owner) {
        MeetingLiveWordsTests.status($0, .microphone) == .running
      }
      try #require(world.appleEngines.first?.sessions.first).emit(
        .update(finalized: MeetingTimedPiece.untimed("Hello there."), inProgress: ""))
      await MeetingLiveWordsTests.until("one line", live.owner) {
        $0.transcript?.lines.count == 1
      }
      let reply = try #require(Self.ok(await meetings.live([:])))
      let body = try #require(reply["live"] as? [String: Any])
      #expect(body["meetingID"] as? String == meetingID.uuidString)
      #expect(body["engine"] as? String == "apple")
      let lines = try #require(body["lines"] as? [[String: Any]])
      #expect(lines.map { $0["text"] as? String } == ["Hello there."])
      #expect(lines.first?["track"] as? String == "microphone")
      #expect(lines.first?["kind"] as? String == "confirmed")
      let tracks = try #require(body["tracks"] as? [String: [String: Any]])
      #expect(tracks["microphone"]?["status"] as? String == "running")
      #expect(tracks["callSound"]?["status"] as? String == "off:notCaptured")
      #expect(tracks["microphone"]?["droppedAudio"] as? Bool == false)
      // #4254: a session without speech detection, and an uncaptured track, report null.
      #expect(tracks["microphone"]?["detection"] is NSNull)
      #expect(tracks["callSound"]?["detection"] is NSNull)
      // A session with detection reports its counts and the track's epoch.
      let session = try #require(world.appleEngines.first?.sessions.first)
      session.report = LiveDetectionReport(
        run: 2, degraded: false, fed: 48_000, classified: 45_056, silentCycles: 3, coveredCycles: 1,
        pendingCycles: 0, completedDecodes: 4)
      let counted = try #require(Self.ok(await meetings.live([:]))?["live"] as? [String: Any])
      let countedTracks = try #require(counted["tracks"] as? [String: [String: Any]])
      let detection = try #require(countedTracks["microphone"]?["detection"] as? [String: Any])
      #expect(detection["epoch"] as? Int == 1)
      #expect(detection["run"] as? Int == 2)
      #expect(detection["degraded"] as? Bool == false)
      #expect(detection["fed"] as? Int == 48_000)
      #expect(detection["classified"] as? Int == 45_056)
      #expect(detection["silentCycles"] as? Int == 3)
      #expect(detection["coveredCycles"] as? Int == 1)
      #expect(detection["pendingCycles"] as? Int == 0)
      #expect(detection["completedDecodes"] as? Int == 4)
      #expect(countedTracks["callSound"]?["detection"] is NSNull)
      await live.coordinator.stop(reason: .user)
      #expect(await live.owner.waitForCleanups(seconds: 10))
    }

    @Test("detection reports read across two tracks are dropped when the recording ends meanwhile")
    func detectionReportsRevalidatedAfterAllReads() async throws {
      let world = MeetingLiveWordsTests.World()
      world.apple = .ready(world.appleCandidate())
      let live = try MeetingLiveWordsIntegrationTests.Rig(world: world, callSound: true)
      await live.coordinator.start(from: .menu)
      await MeetingLiveWordsTests.until("both running", live.owner) {
        MeetingLiveWordsTests.status($0, .microphone) == .running
          && MeetingLiveWordsTests.status($0, .callSound) == .running
      }
      let sessions = world.appleEngines.flatMap(\.sessions)
      try #require(sessions.count == 2)
      // The first track's read answers; the second is held while the recording ends.
      let reads = OSAllocatedUnfairLock(initialState: 0)
      let hold = MeetingLiveWordsTests.Gate()
      for session in sessions {
        session.report = LiveDetectionReport(
          run: 1, degraded: false, fed: 16_000, classified: 12_288, silentCycles: 1, coveredCycles: 0,
          pendingCycles: 0, completedDecodes: 0)
        session.reportHold = {
          if reads.withLock({ $0 += 1; return $0 }) == 2 { await hold.pass() }
        }
      }
      let reading = Task { await live.owner.detectionReports() }
      await hold.reached(1)
      await live.coordinator.stop(reason: .user)
      hold.open()
      let reports = await reading.value
      #expect(reports.isEmpty, "a recording that ended during the reads reports nothing: \(reports.keys)")
      #expect(await live.owner.waitForCleanups(seconds: 10))
    }

    @Test("live words status reports the saved choice and what it resolves to")
    func liveWordsStatusReportsTheChoice() async throws {
      let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
      settings.commitMeetingLiveWordsChoice(engine: .universal, language: "de")
      let choice = MeetingLiveWordsChoice.Initializer(
        environment: .init(
          settings: settings,
          inventory: {
            .init(
              appleAvailable: true, appleSupportedTags: ["de-DE"], appleInstalledTags: [],
              universalInstalled: true, universalCodes: ["de"])
          },
          appleEquivalent: { _ in "de-DE" }))
      let live = try MeetingLiveWordsIntegrationTests.Rig(
        world: MeetingLiveWordsTests.World(), callSound: false, choiceOwner: choice)
      let meetings = DevControlMeetings(
        sources: .init(coordinator: { live.coordinator }, startFlow: { nil }, transcripts: { nil }))
      let body = try #require(Self.ok(await meetings.liveWordsStatus([:])))
      #expect(body["state"] as? String == "ready")
      #expect(body["engine"] as? String == "universal")
      #expect(body["language"] as? String == "de")
      #expect(body["storedEngine"] as? String == "universal")
      #expect(body["storedLanguage"] as? String == "de")
    }

    @Test("live words status reports stored values and resolution from one settings read")
    func liveWordsStatusIsOneSnapshot() async throws {
      let settings = MeetingLiveWordsChoiceInitializerTests.freshSettings()
      settings.commitMeetingLiveWordsChoice(engine: .apple, language: "de-DE")
      let inventory = Self.GatedInventory(
        .init(
          appleAvailable: true, appleSupportedTags: ["de-DE"], appleInstalledTags: ["de-DE"],
          universalInstalled: true, universalCodes: ["de"]))
      let choice = MeetingLiveWordsChoice.Initializer(
        environment: .init(
          settings: settings, inventory: { await inventory.read() },
          appleEquivalent: { _ in "de-DE" }))
      let live = try MeetingLiveWordsIntegrationTests.Rig(
        world: MeetingLiveWordsTests.World(), callSound: false, choiceOwner: choice)
      let meetings = DevControlMeetings(
        sources: .init(coordinator: { live.coordinator }, startFlow: { nil }, transcripts: { nil }))
      // Only plain strings leave the task (a door reply is not Sendable).
      let status = Task { () -> [String?] in
        let body = Self.ok(await meetings.liveWordsStatus([:]))
        return ["engine", "language", "storedEngine", "storedLanguage"].map {
          body?[$0] as? String
        }
      }
      try await BoundedWait.until(inventory.entered)
      // The user switches engines while the status read is suspended.
      settings.commitMeetingLiveWordsChoice(engine: .universal, language: "de")
      inventory.open.fire()
      let fields = try await BoundedWait.result(of: status).get()
      #expect(fields == ["universal", "de", "universal", "de"])
    }

    typealias GatedInventory = MeetingLiveWordsChoiceInitializerTests.GatedInventory

    @Test("an overlapping meeting.start is refused and keeps the first attempt's engine")
    func overlappingStartKeepsTheOverride() async throws {
      let world = MeetingLiveWordsTests.World()
      world.apple = .ready(world.appleCandidate())
      world.choice = .ready(engine: .universal, language: "de")
      let live = try MeetingLiveWordsIntegrationTests.Rig(world: world, callSound: false)
      let held = MeetingLiveWordsTests.Gate()
      let flow = MeetingStartFlow(
        dependencies: .init(
          isSetUp: { true }, captureCallSound: { false }, isExplained: { true },
          markExplained: {}, canStart: { live.coordinator.phase == .idle },
          start: { entry, callSound, _ in
            await held.pass()
            return await live.coordinator.start(from: entry, captureCallSound: callSound)
          },
          microphoneNeedsAsking: { false }, requestMicrophone: {}, showMeetingPage: {}))
      let meetings = DevControlMeetings(
        sources: .init(coordinator: { live.coordinator }, startFlow: { flow }, transcripts: { nil }))

      let first = Task {
        Self.ok(await meetings.start(["entryPoint": "menu", "liveEngine": "apple"])) != nil
      }
      await PreviewWait.within("the first Start held", onExpiry: held.open) { await held.reached(1) }
      // A refused Start returns at once; one that went ahead would wait on the held gate, so the
      // bound turns that into a failure here instead of the suite's time limit.
      let second = Task {
        Self.code(await meetings.start(["entryPoint": "menu", "liveEngine": "universal"]))
      }
      let code = try await BoundedWait.result(
        of: second, deadline: .seconds(5), onExpiry: held.open
      ).get()
      #expect(code == "busy")
      #expect(live.owner.debugEngineOverrideNextRecording == .apple, "the first override kept")
      held.open()
      #expect(try await BoundedWait.result(of: first).get(), "the first Start succeeded")
      await MeetingLiveWordsTests.until("Apple running", live.owner) {
        MeetingLiveWordsTests.status($0, .microphone) == .running
      }
      #expect(world.forcings == [.apple])
      #expect(world.appleEngines.count == 1 && world.shared.isEmpty)
      await live.coordinator.stop(reason: .user)
      #expect(await live.owner.waitForCleanups(seconds: 10))
    }

    @Test("liveEngine on meeting.start forces one attempt; a refused Start leaves nothing behind")
    func startLiveEngineIsOneAttempt() async throws {
      let world = MeetingLiveWordsTests.World()
      world.apple = .ready(world.appleCandidate())
      world.choice = .ready(engine: .universal, language: "de")
      let live = try MeetingLiveWordsIntegrationTests.Rig(world: world, callSound: false)
      var setUp = true
      let flow = MeetingStartFlow(
        dependencies: .init(
          isSetUp: { setUp }, captureCallSound: { false }, isExplained: { true },
          markExplained: {}, canStart: { live.coordinator.phase == .idle },
          start: { entry, callSound, _ in
            await live.coordinator.start(from: entry, captureCallSound: callSound)
          },
          microphoneNeedsAsking: { false }, requestMicrophone: {}, showMeetingPage: {}))
      let meetings = DevControlMeetings(
        sources: .init(coordinator: { live.coordinator }, startFlow: { flow }, transcripts: { nil }))

      // Forced Apple over a saved Universal choice, for this attempt only.
      _ = try #require(Self.ok(await meetings.start(["entryPoint": "menu", "liveEngine": "apple"])))
      await MeetingLiveWordsTests.until("Apple running", live.owner) {
        MeetingLiveWordsTests.status($0, .microphone) == .running
      }
      #expect(world.forcings == [.apple])
      #expect(world.appleEngines.count == 1 && world.shared.isEmpty)
      await live.coordinator.stop(reason: .user)
      #expect(await live.owner.waitForCleanups(seconds: 10))

      // A Start the flow refuses never reaches capture; its override is cleared anyway.
      setUp = false
      _ = await meetings.start(["entryPoint": "menu", "liveEngine": "apple"])
      #expect(live.owner.debugEngineOverrideNextRecording == nil)
      #expect(world.forcings == [.apple], "no live words attempt for the refused Start")

      // The next ordinary Start follows the saved choice.
      setUp = true
      _ = try #require(Self.ok(await meetings.start(["entryPoint": "menu", "liveEngine": "auto"])))
      await MeetingLiveWordsTests.until("Universal running", live.owner) {
        MeetingLiveWordsTests.status($0, .microphone) == .running
      }
      #expect(world.forcings == [.apple, nil])
      #expect(world.shared.count == 1)
      await live.coordinator.stop(reason: .user)
      #expect(await live.owner.waitForCleanups(seconds: 10))
    }

    @Test("the engine override applies to one recording only")
    func universalOverrideIsOneRecording() async throws {
      let world = MeetingLiveWordsTests.World()
      world.apple = .ready(world.appleCandidate())
      let live = try MeetingLiveWordsIntegrationTests.Rig(world: world, callSound: false)
      let meetings = DevControlMeetings(
        sources: .init(coordinator: { live.coordinator }, startFlow: { nil }, transcripts: { nil }))
      live.owner.debugEngineOverrideNextRecording = .universal
      await live.coordinator.start(from: .menu)
      await MeetingLiveWordsTests.until("Universal running", live.owner) {
        MeetingLiveWordsTests.status($0, .microphone) == .running
      }
      let forced = try #require(Self.ok(await meetings.live([:]))?["live"] as? [String: Any])
      #expect(forced["engine"] as? String == "universal")
      #expect(world.shared.count == 1 && world.appleEngines.isEmpty)
      #expect(live.owner.debugEngineOverrideNextRecording == nil, "consumed by that recording")
      await live.coordinator.stop(reason: .user)
      #expect(await live.owner.waitForCleanups(seconds: 10))
      await live.coordinator.start(from: .menu)
      await MeetingLiveWordsTests.until("Apple running", live.owner) {
        MeetingLiveWordsTests.status($0, .microphone) == .running
      }
      let next = try #require(Self.ok(await meetings.live([:]))?["live"] as? [String: Any])
      #expect(next["engine"] as? String == "apple")
      await live.coordinator.stop(reason: .user)
      #expect(await live.owner.waitForCleanups(seconds: 10))
    }
  }
#endif
