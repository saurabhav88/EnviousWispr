#if DEBUG
  import EnviousWisprCore
  import EnviousWisprLLM
  import EnviousWisprLivePreview
  import EnviousWisprLocalPolish
  import EnviousWisprPipeline
  import Foundation

  /// #3972 C6a: EnviousMeet through the DEBUG control door. Every command goes through the
  /// owner the page and the menu use (`MeetingStartFlow`, `MeetingCoordinator`), checks that the
  /// operation applies before it calls, and reads the owner back afterwards, so a reply states
  /// what happened, never what was asked. Nothing here records transcript text in a log or an
  /// error; text appears only in an explicit `meeting.get` reply.
  @MainActor
  final class DevControlMeetings {
    typealias Result = DevControlDispatcher.Result

    /// The owners, one closure each, so the bootstrapper hands over the live objects and tests
    /// hand over their own. A nil owner is a wiring fault and every command refuses.
    struct Sources {
      let coordinator: @MainActor () -> MeetingCoordinator?
      let startFlow: @MainActor () -> MeetingStartFlow?
      let transcripts: @MainActor () -> TranscriptCoordinator?
      var now: @MainActor () -> Date = { Date() }
      /// #4319: EG-1's bundled server slots (read only); nil when not wired.
      var egOneSlots: (@MainActor () async -> EGOneSlotObservation)?
      /// #5652: the notes apps setup; nil when not wired.
      var noteApps: (@MainActor () -> NoteAppsModel?)?
      /// #5652: whether the meeting's note can be made now. Nil: what the sender's source says.
      var noteContentReady: (@MainActor (UUID) -> Bool)?
    }

    /// Rows `meeting.list` returns when the request names no limit, and the most it may ask.
    static let defaultListLimit = 20
    static let maxListLimit = 200
    /// Turns `meeting.get` returns per page, and the most one page may ask.
    static let defaultTurnLimit = 200
    static let maxTurnLimit = 500

    /// A `meeting.start` is awaiting its outcome; another is refused until it returns.
    private var startInFlight = false
    private var importing: (id: UUID, fixture: DevControlMeetingFixture)?
    /// The accepted import's work, so a test can await it.
    private(set) var importTask: Task<Void, Never>?
    private var importReceipts: [(id: UUID, fixture: DevControlMeetingFixture, outcome: Result)] = []
    /// The most stored transcript text `meeting.get` returns whole; larger asks page the turns.
    static let maxTextBytes = 256 * 1024

    let sources: Sources

    init(sources: Sources) {
      self.sources = sources
    }

    /// Every command refuses without its owners.
    static func unwired() -> DevControlMeetings {
      DevControlMeetings(
        sources: Sources(coordinator: { nil }, startFlow: { nil }, transcripts: { nil }))
    }

    var unwiredResult: Result {
      .failure(.notWired, "the EnviousMeet owners are not wired")
    }

    // MARK: - Start and stop

    /// `{entryPoint: <MeetingEntryPoint>, callSound?: Bool}`. The call-sound choice is this request's
    /// only; the saved setting is never changed. The explainer and the microphone prompt are
    /// never answered for the caller: `waitingForExplainer` means the page shows the explainer.
    func start(_ args: [String: Any]) async -> Result {
      guard Set(args.keys).isSubset(of: ["entryPoint", "callSound", "liveEngine"]) else {
        return .failure(.badArgs, "meeting.start takes entryPoint, callSound and liveEngine only")
      }
      // #3973, #4105: `apple` or `universal` makes this one recording's live words use that
      // engine (the stored language matched to it; never stored, never downloaded); `auto` uses
      // the stored choice.
      var forcing: LivePreviewEngineChoice?
      if let value = args["liveEngine"] {
        guard let name = value as? String, ["auto", "apple", "universal"].contains(name) else {
          return .failure(.badArgs, "liveEngine must be auto, apple or universal")
        }
        forcing = LivePreviewEngineChoice(rawValue: name)
      }
      guard let raw = args["entryPoint"] as? String,
        let entryPoint = MeetingEntryPoint(rawValue: raw)
      else {
        return .failure(.badArgs, "entryPoint must be a MeetingEntryPoint name")
      }
      var callSound: Bool?
      if let value = args["callSound"] {
        guard let flag = DevControlSettings.Codec.bool(value) else {
          return .failure(.badArgs, "callSound must be a JSON boolean")
        }
        callSound = flag
      }
      guard let flow = sources.startFlow(), let coordinator = sources.coordinator() else {
        return unwiredResult
      }
      // One door Start at a time: the override is one shared slot, so an overlapping Start would
      // overwrite or clear the first attempt's engine (Codex chunk 4 review).
      guard !startInFlight else {
        return .failure(.busy, "another meeting.start is still running")
      }
      startInFlight = true
      defer { startInFlight = false }
      coordinator.liveWords?.debugEngineOverrideNextRecording = forcing
      let outcome = await flow.requestStart(from: entryPoint, captureCallSound: callSound)
      // A start that never reached capture leaves nothing for a later meeting.
      coordinator.liveWords?.debugEngineOverrideNextRecording = nil
      return .ok(Self.encode(outcome))
    }

    /// `{meetingID}`: stops that meeting's recording. Any other meeting, or none recording, is
    /// refused before the owner is called.
    func stop(_ args: [String: Any]) async -> Result {
      let meetingID: UUID
      switch Self.meetingID(args, allowed: ["meetingID"]) {
      case .failure(let result): return result
      case .success(let id): meetingID = id
      }
      guard let coordinator = sources.coordinator() else { return unwiredResult }
      guard case .recording(let recording, _) = coordinator.phase, recording == meetingID else {
        return .failure(.notRecording, "that meeting is not the one recording")
      }
      await coordinator.stop(reason: .user)
      guard let record = coordinator.record(id: meetingID) else {
        return .ok(["meetingID": meetingID.uuidString, "stopped": true, "state": NSNull()])
      }
      return .ok([
        "meetingID": meetingID.uuidString, "stopped": coordinator.phase == .idle,
        "state": record.state.rawValue,
      ])
    }

    // MARK: - Reads

    /// The local pass may outlast one socket request. Return the new ID first;
    /// a read-only request observes the outcome for that exact fixture.
    func startImport(_ args: [String: Any]) -> Result {
      let id: UUID
      switch Self.meetingID(args, allowed: ["meetingID", "audio", "transcript", "title", "facts"]) {
      case .failure(let result): return result
      case .success(let value): id = value
      }
      let fixture: DevControlMeetingFixture
      do { fixture = try DevControlMeetingFixture(args.filter { $0.key != "meetingID" }) } catch {
        return .failure(
          .badArgs,
          "meeting.import takes an absolute WAV path and optional transcript path, title and facts path")
      }
      guard let coordinator = sources.coordinator() else { return unwiredResult }
      let accepted = Result.ok(["meetingID": id.uuidString, "state": "importing"])
      if let previous = importReceipts.first(where: { $0.id == id })?.fixture
        ?? (importing?.id == id ? importing?.fixture : nil)
      {
        return previous == fixture
          ? accepted : .failure(.badArgs, "the import ID already belongs to different inputs")
      }
      guard importing == nil else { return .failure(.busy, "another fixture is being imported") }
      guard coordinator.record(id: id) == nil else {
        return .errorWithReceipt(
          code: DevControlDispatcher.ErrorCode.rejected.rawValue,
          message: "a meeting already has that ID; read the saved meeting with meeting.get",
          receipt: ["meetingID": id.uuidString])
      }
      importing = (id, fixture)
      importTask = Task { @MainActor [weak self] in
        guard let self else { return }
        let outcome: Result
        do {
          // Read before the import, so a bad facts file leaves no meeting behind.
          let facts = try await Task.detached(priority: .utility) { try fixture.facts() }.value
          let record = try await coordinator.importFixture(fixture, meetingID: id)
          var factsSaved = true
          if let facts {
            factsSaved = await coordinator.documents.recordFacts(
              id, facts.meetingFacts(for: record, capturedAt: sources.now()))
          }
          if !factsSaved {
            outcome = .errorWithReceipt(
              code: DevControlDispatcher.ErrorCode.storeFailed.rawValue,
              message: "the meeting was imported but its facts were not saved",
              receipt: ["meetingID": id.uuidString, "state": "ready"])
          } else if let failure = record.failureCode {
            outcome = .errorWithReceipt(
              code: DevControlDispatcher.ErrorCode.checkFailed.rawValue,
              message: "the local transcription finished with gaps",
              receipt: ["meetingID": id.uuidString, "state": "ready", "failureCode": failure])
          } else {
            outcome = .ok(["meetingID": id.uuidString, "state": "ready"])
          }
        } catch {
          let (code, message) = Self.fixtureFailure(error)
          outcome = .errorWithReceipt(
            code: code.rawValue, message: message, receipt: ["meetingID": id.uuidString])
        }
        importing = nil
        importReceipts.append((id, fixture, outcome))
        if importReceipts.count > 16 { importReceipts.removeFirst() }
      }
      return accepted
    }

    func importStatus(_ args: [String: Any]) -> Result {
      switch Self.meetingID(args, allowed: ["meetingID"]) {
      case .failure(let result): return result
      case .success(let id):
        guard sources.coordinator() != nil else { return unwiredResult }
        if importing?.id == id { return .ok(["meetingID": id.uuidString, "state": "importing"]) }
        return importReceipts.first { $0.id == id }?.outcome
          ?? .failure(.unknownReceipt, "no active receipt has that ID; use meeting.get for a saved meeting")
      }
    }

    private static func fixtureFailure(_ error: Error) -> (DevControlDispatcher.ErrorCode, String) {
      switch error as? DevControlMeetingFixture.InputError {
      case .audio: return (.badValue, "the WAV is missing, unreadable, empty or incompatible")
      case .transcript: return (.badValue, "the fixture transcript is unreadable or has invalid turns")
      case .busy: return (.busy, "a meeting capture or after-recording pass is active")
      case .engine: return (.checkFailed, "no local meeting speech engine is ready")
      case .facts: return (.badValue, "the facts file is unreadable or has invalid facts")
      case .arguments: return (.badArgs, "the fixture arguments are invalid")
      case .storage, nil:
        if error is CancellationError { return (.superseded, "the fixture import was interrupted") }
        return (.storeFailed, "the fixture could not be completed and published")
      }
    }

    /// `{}`: the coordinator's live state, with the Start flow's pending steps.
    func status(_ args: [String: Any]) -> Result {
      guard args.isEmpty else { return .failure(.badArgs, "meeting.status takes no arguments") }
      guard let coordinator = sources.coordinator(), let flow = sources.startFlow() else {
        return unwiredResult
      }
      var phase: [String: Any]
      switch coordinator.phase {
      case .idle: phase = ["name": "idle"]
      case .starting: phase = ["name": "starting"]
      case .recording(let id, let startedAt):
        phase = [
          "name": "recording", "meetingID": id.uuidString,
          "startedAt": startedAt.formatted(Self.timestamp),
          "elapsedMs": max(0, Int(sources.now().timeIntervalSince(startedAt) * 1_000)),
        ]
      case .stopping(let id): phase = ["name": "stopping", "meetingID": id.uuidString]
      }
      let processing: Any =
        coordinator.processing.map { processing -> [String: Any] in
          [
            "meetingID": processing.meetingID.uuidString,
            "stage": Self.encode(processing.stage),
            "waitingForDictation": processing.waitingForDictation,
          ]
        } ?? NSNull()
      let pass: Any =
        coordinator.passDiagnostics.map { pass -> [String: Any] in
          ["unitInFlight": pass.isUnitInFlight, "engineResident": pass.isEngineResident]
        } ?? NSNull()
      return .ok([
        "phase": phase,
        "processing": processing,
        "pass": pass,
        // Not exposed by the pass while it runs; reported in `meeting.ended` at its end.
        "yieldCount": NSNull(),
        "notice": coordinator.notice.map { Self.name($0) as Any } ?? NSNull(),
        "callSoundStatus": coordinator.callSoundStatus.map { $0.rawValue as Any } ?? NSNull(),
        "boundMicrophoneUID": coordinator.boundMicrophoneUID as Any? ?? NSNull(),
        "workInFlight": coordinator.isWorkInFlight,
        "pendingExplainer": flow.pendingExplainer.map { $0.rawValue as Any } ?? NSNull(),
        "waitingForMicrophone": flow.waitingForMicrophone.map { $0.rawValue as Any } ?? NSNull(),
        "meetingCount": coordinator.meetings.count,
        "newerFormatCount": coordinator.newerFormatMeetings.count,
      ])
    }

    /// `{limit?}`: saved meetings, newest first, as their records say.
    func list(_ args: [String: Any]) -> Result {
      guard Set(args.keys).isSubset(of: ["limit"]) else {
        return .failure(.badArgs, "meeting.list takes limit only")
      }
      var limit = Self.defaultListLimit
      if let raw = args["limit"] {
        guard let value = DevControlSettings.Codec.exactInteger(raw, Int.self), (1...Self.maxListLimit).contains(value) else {
          return .failure(.badArgs, "limit must be an integer from 1 to \(Self.maxListLimit)")
        }
        limit = value
      }
      guard let coordinator = sources.coordinator() else { return unwiredResult }
      let meetings = coordinator.meetings
      return .ok([
        "meetings": meetings.prefix(limit).map { summary($0, coordinator: coordinator) },
        "total": meetings.count,
        "limit": limit,
      ])
    }

    /// `{meetingID, turnOffset?, turnLimit?, includeText?}`: one meeting and its own History row,
    /// found through the meeting's transcript id. Stored turns (every turn, echo flagged) and
    /// the default visible projection are reported separately; `includeText` adds the stored
    /// text when it is at most `maxTextBytes`.
    func get(_ args: [String: Any]) async -> Result {
      let meetingID: UUID
      switch Self.meetingID(
        args, allowed: ["meetingID", "turnOffset", "turnLimit", "includeText"])
      {
      case .failure(let result): return result
      case .success(let id): meetingID = id
      }
      var offset = 0
      if let raw = args["turnOffset"] {
        guard let value = DevControlSettings.Codec.exactInteger(raw, Int.self), value >= 0 else {
          return .failure(.badArgs, "turnOffset must be a non-negative integer")
        }
        offset = value
      }
      var limit = Self.defaultTurnLimit
      if let raw = args["turnLimit"] {
        guard let value = DevControlSettings.Codec.exactInteger(raw, Int.self), (1...Self.maxTurnLimit).contains(value) else {
          return .failure(.badArgs, "turnLimit must be an integer from 1 to \(Self.maxTurnLimit)")
        }
        limit = value
      }
      var includeText = false
      if let raw = args["includeText"] {
        guard let flag = DevControlSettings.Codec.bool(raw) else {
          return .failure(.badArgs, "includeText must be a JSON boolean")
        }
        includeText = flag
      }
      guard let coordinator = sources.coordinator(), let transcripts = sources.transcripts() else {
        return unwiredResult
      }
      guard let record = coordinator.record(id: meetingID) else {
        return .failure(.notFound, "no meeting has that id")
      }
      var reply: [String: Any] = ["meeting": summary(record, coordinator: coordinator)]
      let saved: Transcript?
      do { saved = try await transcripts.savedRowForDiagnostics(id: record.transcriptID) }
      catch { return .failure(.catalogUnavailable, "could not read the meeting's saved transcript") }
      guard coordinator.record(id: meetingID)?.committedTranscriptGeneration == record.committedTranscriptGeneration
      else { return .failure(.catalogUnavailable, "the meeting transcript changed during the read") }
      guard let row = saved else {
        reply["transcript"] = NSNull()
        return .ok(reply)
      }
      let textBytes = row.text.utf8.count
      if includeText, textBytes > Self.maxTextBytes {
        return .failure(
          .tooLarge, "the stored text is \(textBytes) bytes; page the turns instead")
      }
      // #3973 C2: the row's own generation's echo lines (a kept row while a rerun runs).
      let echo = transcripts.meetingPresenter.meetingEchoTurnIDs(of: row) ?? []
      let turns = row.turns ?? []
      let page = turns.dropFirst(offset).prefix(limit)
      let projection = transcripts.meetingPresenter.meetingProjection(of: row)
      var projected: [String: Any]
      switch projection {
      case .visible(let visible, _):
        projected = ["kind": "visible", "visibleTurnIDs": visible.map(\.id)]
      case .everythingHidden: projected = ["kind": "everythingHidden"]
      case .unavailable: projected = ["kind": "unavailable"]
      }
      var transcript: [String: Any] = [
        "rowID": row.id.uuidString,
        "textBytes": textBytes,
        "speakerNames": row.speakerNames ?? [:],
        "echoTurnIDs": echo.sorted(),
        "totalTurns": turns.count,
        "turnOffset": offset,
        "turns": page.map { turn -> [String: Any] in
          [
            "id": turn.id, "speakerId": turn.speakerId,
            "startMs": turn.startMs as Any? ?? NSNull(), "endMs": turn.endMs as Any? ?? NSNull(),
            "range": [turn.originalTextRange.lowerBound, turn.originalTextRange.upperBound],
            "echo": echo.contains(turn.id),
            // #3973 C3: word or segment (Whisper) timing.
            "granularity": turn.effectiveGranularity.rawValue,
            "text": TranscriptDocumentPresenter.slice(row.text, turn.originalTextRange),
          ]
        },
        "projection": projected,
        // #3973 C2: the attempt this History row came from (nil before attempts).
        "attemptID": row.meetingTranscriptAttemptID?.uuidString as Any? ?? NSNull(),
        "backendType": row.backendType.rawValue,
      ]
      if includeText { transcript["text"] = row.text }
      reply["transcript"] = transcript
      return .ok(reply)
    }

    // MARK: - Changes

    /// `{meetingID, engine?}`: Transcribe again, on `engine` (default `parakeet`, #3973 C2).
    /// Refused when the coordinator does not offer it (`canTranscribeAgain`, the same answer the
    /// detail view shows, #4008); succeeds only when `transcribeAgain` itself reports the
    /// meeting queued, never from the state read back.
    func retry(_ args: [String: Any]) async -> Result {
      var engine = MeetingEngineChoice.parakeet
      if let value = args["engine"] {
        guard let name = value as? String, let choice = MeetingEngineChoice(rawValue: name) else {
          let names = MeetingEngineChoice.allCases.map(\.rawValue).joined(separator: ", ")
          return .failure(.badArgs, "engine must be one of: \(names)")
        }
        engine = choice
      }
      return await change(args, name: "retry", allowed: ["meetingID", "engine"]) {
        coordinator, record in
        coordinator.canTranscribeAgain(record.id)
          ? nil : "Transcribe again is not offered for this meeting now"
      } run: { coordinator, id in
        await coordinator.transcribeAgain(meetingID: id, engine: engine)
      } check: { _ in true }
    }

    /// `{meetingID}`: Delete audio, keeping the transcript.
    func deleteAudio(_ args: [String: Any]) async -> Result {
      await change(args, name: "deleteAudio") { _, record in
        guard record.state != .notesOnly else { return "the meeting recorded no audio" }
        return record.audioKept ? nil : "the meeting's audio is already deleted"
      } run: { coordinator, id in
        await coordinator.deleteAudio(meetingID: id)
        return true
      } check: { record in
        record.map { !$0.audioKept } ?? false
      }
    }

    /// `{meetingID}`: Delete meeting. A meeting whose files a timed-out close still owns is
    /// only marked; the next launch finishes it, and the reply says so.
    func delete(_ args: [String: Any]) async -> Result {
      let meetingID: UUID
      switch Self.meetingID(args, allowed: ["meetingID"]) {
      case .failure(let result): return result
      case .success(let id): meetingID = id
      }
      guard let coordinator = sources.coordinator() else { return unwiredResult }
      guard let record = coordinator.record(id: meetingID) else {
        return .failure(.notFound, "no meeting has that id")
      }
      guard record.isWritableByThisBuild else {
        return .failure(.rejected, "a newer version saved that meeting")
      }
      await coordinator.delete(meetingID: meetingID)
      if let after = coordinator.record(id: meetingID) {
        guard after.deletionRequested else {
          return .failure(.rejected, "the meeting was not deleted")
        }
        return .ok(["meetingID": meetingID.uuidString, "deleted": false, "markedForDeletion": true])
      }
      return .ok(["meetingID": meetingID.uuidString, "deleted": true, "markedForDeletion": false])
    }

    /// The shared shape of retry and delete-audio: the meeting exists, is writable, is not
    /// recording, being transcribed or held by a timed-out close, and passes `refusal`; the
    /// owner runs; the record read back passes `check`, or the reply says it did not happen.
    private func change(
      _ args: [String: Any], name: String, allowed: Set<String> = ["meetingID"],
      refusal: (MeetingCoordinator, MeetingRecord) -> String?,
      run: (MeetingCoordinator, UUID) async -> Bool,
      check: (MeetingRecord?) -> Bool
    ) async -> Result {
      let meetingID: UUID
      switch Self.meetingID(args, allowed: allowed) {
      case .failure(let result): return result
      case .success(let id): meetingID = id
      }
      guard let coordinator = sources.coordinator() else { return unwiredResult }
      guard let record = coordinator.record(id: meetingID) else {
        return .failure(.notFound, "no meeting has that id")
      }
      guard record.isWritableByThisBuild else {
        return .failure(.rejected, "a newer version saved that meeting")
      }
      guard !Self.isBusy(meetingID, coordinator) else {
        return .failure(.busy, "the meeting is recording, being transcribed or being closed")
      }
      if let reason = refusal(coordinator, record) {
        return .failure(.rejected, reason)
      }
      let accepted = await run(coordinator, meetingID)
      let after = coordinator.record(id: meetingID)
      guard accepted, check(after) else {
        return .failure(.rejected, "\(name) did not change the meeting")
      }
      return .ok([
        "meetingID": meetingID.uuidString, "state": after?.state.rawValue as Any? ?? NSNull(),
      ])
    }

    private static func isBusy(_ meetingID: UUID, _ coordinator: MeetingCoordinator) -> Bool {
      if coordinator.processing?.meetingID == meetingID || coordinator.isCloseOwned(meetingID) {
        return true
      }
      switch coordinator.phase {
      case .recording(let id, _), .stopping(let id): return id == meetingID
      case .starting, .idle: return false
      }
    }

    // MARK: - Notes, summary and live words (R55)

    /// `{meetingID}`: the meeting's notes as the documents owner holds them, read from disk first.
    func notesGet(_ args: [String: Any]) async -> Result {
      let meetingID: UUID
      switch Self.meetingID(args, allowed: ["meetingID"]) {
      case .failure(let result): return result
      case .success(let id): meetingID = id
      }
      guard let coordinator = sources.coordinator() else { return unwiredResult }
      guard coordinator.record(id: meetingID) != nil else {
        return .failure(.notFound, "no meeting has that id")
      }
      let documents = coordinator.documents
      let loaded = await documents.load(meetingID)
      let notes = documents.notes(meetingID)
      guard notes.utf8.count <= Self.maxTextBytes else {
        return .failure(.tooLarge, "the notes are \(notes.utf8.count) bytes")
      }
      return .ok([
        "meetingID": meetingID.uuidString, "loaded": loaded,
        "loadState": Self.name(documents.loadState(meetingID)),
        "notes": notes, "unsaved": documents.hasUnsavedNotes(meetingID),
      ])
    }

    /// `{meetingID, notes}`: types the notes as the Notes tab does, then saves them now. The
    /// reply says whether the notes on disk are the ones sent.
    func notesSet(_ args: [String: Any]) async -> Result {
      let meetingID: UUID
      switch Self.meetingID(args, allowed: ["meetingID", "notes"]) {
      case .failure(let result): return result
      case .success(let id): meetingID = id
      }
      guard let text = args["notes"] as? String else {
        return .failure(.badArgs, "notes must be a string")
      }
      guard text.utf8.count <= Self.maxTextBytes else {
        return .failure(.tooLarge, "notes may be at most \(Self.maxTextBytes) bytes")
      }
      guard let coordinator = sources.coordinator() else { return unwiredResult }
      guard let record = coordinator.record(id: meetingID) else {
        return .failure(.notFound, "no meeting has that id")
      }
      guard record.isWritableByThisBuild, !record.deletionRequested else {
        return .failure(.rejected, "that meeting cannot be edited")
      }
      let documents = coordinator.documents
      guard await documents.load(meetingID), documents.canEdit(meetingID) else {
        return .failure(.rejected, "the meeting's notes could not be read")
      }
      documents.setNotes(meetingID, text)
      let saved = await documents.flush(meetingID)
      guard saved, documents.notes(meetingID) == text else {
        return .failure(.rejected, "the notes were not saved")
      }
      return .ok(["meetingID": meetingID.uuidString, "saved": true, "bytes": text.utf8.count])
    }

    /// `{meetingID}`: the summary as the Summary tab shows it: its text and origin, whether it is
    /// out of date or owed, and what the summary owner is doing.
    func summaryGet(_ args: [String: Any]) async -> Result {
      let meetingID: UUID
      switch Self.meetingID(args, allowed: ["meetingID"]) {
      case .failure(let result): return result
      case .success(let id): meetingID = id
      }
      guard let coordinator = sources.coordinator(), let summaries = coordinator.summaries else {
        return unwiredResult
      }
      guard coordinator.record(id: meetingID) != nil else {
        return .failure(.notFound, "no meeting has that id")
      }
      let documents = coordinator.documents
      let loaded = await documents.load(meetingID)
      let text = documents.summary(meetingID)
      if let text, text.utf8.count > Self.maxTextBytes {
        return .failure(.tooLarge, "the summary is \(text.utf8.count) bytes")
      }
      let manifest = documents.manifest(meetingID)
      return .ok([
        "meetingID": meetingID.uuidString, "loaded": loaded,
        "summary": text as Any? ?? NSNull(),
        "origin": manifest?.summary.map { $0.origin.rawValue as Any } ?? NSNull(),
        "pending": manifest?.summaryPending ?? false,
        "outOfDate": summaries.isOutOfDate(meetingID),
        "writing": summaries.isWriting(meetingID),
        "activity": summaries.activity[meetingID].map { Self.name($0) as Any } ?? NSNull(),
        "configurationProblem":
          summaries.configurationProblem().map { Self.name($0) as Any } ?? NSNull(),
      ])
    }

    /// `{meetingID, replace?}`: the Summary tab's Write summary / Write again. A summary the
    /// user edited is replaced only with `replace: true` (the tab's confirmation). The reply is
    /// the start, never the finished summary: poll `meeting.summary.get`.
    func summaryWrite(_ args: [String: Any]) async -> Result {
      let meetingID: UUID
      switch Self.meetingID(args, allowed: ["meetingID", "replace"]) {
      case .failure(let result): return result
      case .success(let id): meetingID = id
      }
      var replace = false
      if let raw = args["replace"] {
        guard let flag = DevControlSettings.Codec.bool(raw) else {
          return .failure(.badArgs, "replace must be a JSON boolean")
        }
        replace = flag
      }
      guard let coordinator = sources.coordinator(), let summaries = coordinator.summaries else {
        return unwiredResult
      }
      guard let record = coordinator.record(id: meetingID) else {
        return .failure(.notFound, "no meeting has that id")
      }
      guard record.isWritableByThisBuild, !record.deletionRequested else {
        return .failure(.rejected, "that meeting cannot be changed")
      }
      if let problem = summaries.configurationProblem() {
        return .failure(.rejected, "no summary can be written: \(Self.name(problem))")
      }
      switch await summaries.requestWrite(meetingID) {
      case .started:
        return .ok(["meetingID": meetingID.uuidString, "outcome": "started"])
      case .needsConfirmation(let sha):
        guard replace else {
          return .ok(["meetingID": meetingID.uuidString, "outcome": "needsConfirmation"])
        }
        summaries.writeAgain(meetingID, replacing: sha)
        return .ok(["meetingID": meetingID.uuidString, "outcome": "started", "replaced": true])
      case .refused:
        return .ok([
          "meetingID": meetingID.uuidString, "outcome": "refused",
          "activity": summaries.activity[meetingID].map { Self.name($0) as Any } ?? NSNull(),
        ])
      }
    }

    /// #4319 `meeting.egOneSlots`: what EG-1's bundled server slots are doing, content-free, so
    /// a Live UAT can see a cancelled summary stop generating and free its slot. Read only:
    /// it starts, loads and changes nothing, and works while a summary holds the server.
    func egOneSlots(_ args: [String: Any]) async -> Result {
      guard args.isEmpty else {
        return .failure(.badArgs, "meeting.egOneSlots takes no arguments")
      }
      guard let observe = sources.egOneSlots else { return unwiredResult }
      switch await observe() {
      case .observed(let snapshot):
        return .ok([
          "state": "observed", "launchGeneration": snapshot.launchGeneration,
          "slots": snapshot.slots.map { slot -> [String: Any] in
            [
              "id": slot.id, "isProcessing": slot.isProcessing,
              "taskID": slot.taskID as Any? ?? NSNull(),
              "decodedTokens": slot.decodedTokens as Any? ?? NSNull(),
              "remainingTokens": slot.remainingTokens as Any? ?? NSNull(),
            ]
          },
        ])
      case .unavailable: return .ok(["state": "unavailable"])
      case .unsupported: return .ok(["state": "unsupported"])
      case .httpStatus(let code): return .ok(["state": "httpStatus", "status": code])
      case .transportFailed: return .ok(["state": "transportFailed"])
      case .malformed: return .ok(["state": "malformed"])
      case .replaced: return .ok(["state": "replaced"])
      }
    }

    /// `{}` (#4105): the live words choice a meeting would use now, read without saving a guess:
    /// `engine`, `language` and `state` (`ready`, `notDownloaded`, `notSetUp`, with an optional
    /// `suggestion` for not set up), plus the stored values.
    func liveWordsStatus(_ args: [String: Any]) async -> Result {
      guard args.isEmpty else {
        return .failure(.badArgs, "meeting.liveWordsStatus takes no arguments")
      }
      guard let coordinator = sources.coordinator(), let owner = coordinator.liveWords?.choiceOwner
      else { return unwiredResult }
      let snapshot = await owner.peek()
      var body: [String: Any] = [
        "storedEngine": snapshot.storedEngine?.rawValue as Any? ?? NSNull(),
        "storedLanguage": snapshot.storedLanguage as Any? ?? NSNull(),
      ]
      switch snapshot.resolution {
      case .ready(let engine, let language):
        body["state"] = "ready"
        body["engine"] = engine.rawValue
        body["language"] = language
      case .notDownloaded(let engine, let language):
        body["state"] = "notDownloaded"
        body["engine"] = engine.rawValue
        body["language"] = language
      case .notSetUp(let suggestion):
        body["state"] = "notSetUp"
        body["engine"] = NSNull()
        body["language"] = NSNull()
        body["suggestion"] =
          suggestion.map { ["engine": $0.engine.rawValue, "language": $0.language] } as Any?
          ?? NSNull()
      }
      return .ok(body)
    }

    /// `{}`: the live words of the meeting recording now (memory only, R59), or null.
    func live(_ args: [String: Any]) async -> Result {
      guard args.isEmpty else { return .failure(.badArgs, "meeting.live takes no arguments") }
      guard let coordinator = sources.coordinator() else { return unwiredResult }
      guard coordinator.liveTranscript != nil else { return .ok(["live": NSNull()]) }
      // #4254: read first, then the transcript, so both describe the recording after the await.
      let detection = await coordinator.liveWords?.detectionReports() ?? [:]
      guard let live = coordinator.liveTranscript else { return .ok(["live": NSNull()]) }
      return .ok([
        "live": [
          "meetingID": live.meetingID.uuidString,
          // #3973: the engine the recording's live words use (null before it is chosen, or
          // once the recording ended).
          "engine": coordinator.liveWords?.currentEngine.map { $0 == .apple ? "apple" : "universal" }
            as Any? ?? NSNull(),
          // #4105: the language code the recording's live words run in (null before chosen).
          "language": coordinator.liveWords?.currentLanguage as Any? ?? NSNull(),
          "lines": live.lines.map { line -> [String: Any] in
            [
              "id": line.id, "track": line.track.rawValue, "kind": Self.name(line.kind),
              "startMs": line.startMs, "endMs": line.endMs, "text": line.text,
            ]
          },
          // #3973: each track's live-words state, by track name.
          "tracks": Dictionary(
            uniqueKeysWithValues: live.tracks.map { track, state -> (String, Any) in
              (
                track.rawValue,
                [
                  "status": Self.name(state.status), "droppedAudio": state.droppedAudio,
                  // #4254: the track's session epoch and speech detection counts, or null.
                  "detection": Self.detection(detection[track]),
                ] as [String: Any]
              )
            }),
        ] as [String: Any]
      ])
    }

    /// #4254: one track's detection report as the door shows it; null when unknown.
    static func detection(_ entry: (epoch: Int, report: LiveDetectionReport?)?) -> Any {
      guard let entry, let report = entry.report else { return NSNull() }
      return [
        "epoch": entry.epoch, "run": report.run, "degraded": report.degraded, "fed": report.fed,
        "classified": report.classified, "silentCycles": report.silentCycles,
        "coveredCycles": report.coveredCycles, "pendingCycles": report.pendingCycles,
        "completedDecodes": report.completedDecodes,
      ] as [String: Any]
    }

    static func name(_ kind: LiveWordsAssembler.Line.Kind) -> String {
      switch kind {
      case .confirmed: return "confirmed"
      case .uncertain: return "uncertain"
      case .provisional: return "provisional"
      }
    }

    /// `running`, `starting`, `off:<reason>` or `stopped:<reason>`.
    static func name(_ status: MeetingLiveWords.Status) -> String {
      switch status {
      case .starting: return "starting"
      case .running: return "running"
      case .off(let reason):
        switch reason {
        case .notCaptured: return "off:notCaptured"
        case .notSetUp: return "off:notSetUp"
        case .engineNotDownloaded(let engine, _):
          return "off:engineNotDownloaded:\(engine == .apple ? "apple" : "universal")"
        case .previousStillClosing: return "off:previousStillClosing"
        case .couldNotStart: return "off:couldNotStart"
        case .unavailable: return "off:unavailable"
        case .modelBeingRemoved: return "off:modelBeingRemoved"
        }
      case .stopped(let reason):
        switch reason {
        case .engineFailed: return "stopped:engineFailed"
        case .restartTimedOut: return "stopped:restartTimedOut"
        case .restartFailed: return "stopped:restartFailed"
        case .modelRemoved: return "stopped:modelRemoved"
        }
      }
    }

    static func name(_ state: MeetingDocumentsOwner.LoadState) -> String {
      switch state {
      case .notLoaded: return "notLoaded"
      case .loading: return "loading"
      case .loaded: return "loaded"
      case .failed: return "failed"
      }
    }

    static func name(_ activity: MeetingSummaryOwner.Activity) -> String {
      switch activity {
      case .waiting: return "waiting"
      case .writing: return "writing"
      case .failed(let problem): return "failed:" + name(problem)
      }
    }

    static func name(_ problem: MeetingSummaryOwner.Problem) -> String {
      switch problem {
      case .noProvider: return "noProvider"
      case .notForSummaries: return "notForSummaries"
      case .notReady: return "notReady"
      case .ollamaTooOld: return "ollamaTooOld"
      case .modelLimit(let limit): return limit.reason == .tooLong ? "tooLong" : "truncated"
      case .providerFailed: return "providerFailed"
      case .notesUnreadable: return "notesUnreadable"
      case .storageFailed: return "storageFailed"
      case .cloudNoModel: return "cloudNoModel"
      case .cloudModelUnavailable: return "cloudModelUnavailable"
      }
    }

    // MARK: - Encoding

    private static let timestamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    private func summary(_ record: MeetingRecord, coordinator: MeetingCoordinator) -> [String: Any]
    {
      var tracks: [String: Any] = [:]
      for kind in MeetingTrackKind.allCases {
        let segments = record.segments[kind] ?? []
        tracks[kind.rawValue] = [
          "status": record.trackStatus[kind].map { $0.rawValue as Any } ?? NSNull(),
          "segments": segments.count,
          "frames": segments.reduce(0) { $0 + $1.frameCount },
          "firstStartMs": segments.first.map { $0.startMs as Any } ?? NSNull(),
          "lastEndMs": segments.last.map { $0.endMs as Any } ?? NSNull(),
          "gaps": record.gaps[kind]?.count ?? 0,
          "speakerOutcome": record.speakerOutcomes[kind].map { $0.rawValue as Any } ?? NSNull(),
        ]
      }
      return [
        "meetingID": record.id.uuidString,
        "transcriptID": record.transcriptID.uuidString,
        "createdAt": record.createdAt.formatted(Self.timestamp),
        "endedAt": record.endedAt.map { $0.formatted(Self.timestamp) as Any } ?? NSNull(),
        "state": record.state.rawValue,
        "engine": record.engine.rawValue,
        "hasTitle": record.title?.isEmpty == false,
        "durationMs": record.recordedDurationMs,
        "audioKept": record.audioKept,
        "deletionRequested": record.deletionRequested,
        "failureCode": record.failureCode as Any? ?? NSNull(),
        "wasInterrupted": record.wasInterrupted as Any? ?? NSNull(),
        "echoTurnCount": record.echoTurnIDs.count,
        "closeOwned": coordinator.isCloseOwned(record.id),
        "writable": record.isWritableByThisBuild,
        "tracks": tracks,
        // #3973 C2: the attempt still to finish and the committed transcript's generation.
        "formatVersion": record.formatVersion,
        "pendingAttempt": record.pendingAttempt.map {
          [
            "attemptID": $0.attemptID.uuidString, "engine": $0.requestedEngine.rawValue,
            "language": $0.requestedEffectiveLanguage as Any? ?? NSNull(),
          ] as Any
        } ?? NSNull(),
        "committedAttemptID": record.committedTranscriptGeneration?.uuidString as Any? ?? NSNull(),
        "requestedTranscriptEngine": record.requestedTranscriptEngine?.rawValue as Any? ?? NSNull(),
        "transcriptEngineUsed": record.transcriptEngineUsed?.rawValue as Any? ?? NSNull(),
        "transcriptEngineFallbackReason":
          record.transcriptEngineFallbackReason?.rawValue as Any? ?? NSNull(),
        // #5414: set only when the reason is languageNotSupported.
        "transcriptEngineFallbackLanguage":
          record.transcriptEngineFallbackLanguage as Any? ?? NSNull(),
        "commitReceiptPending": coordinator.isCommitReceiptPending(record.id),
      ]
    }

    static func encode(_ outcome: MeetingStartFlow.Outcome) -> [String: Any] {
      switch outcome {
      case .waitingForExplainer: return ["outcome": "waitingForExplainer"]
      case .joinedMicrophonePrompt: return ["outcome": "joinedMicrophonePrompt"]
      case .cancelled: return ["outcome": "cancelled"]
      case .notIdle: return ["outcome": "notIdle"]
      case .setupRequired: return ["outcome": "setupRequired"]
      case .needsAttention: return ["outcome": "needsAttention"]
      case .noTranscriptionEngine: return ["outcome": "noTranscriptionEngine"]
      case .started(let start):
        switch start {
        case .recording(let id): return ["outcome": "recording", "meetingID": id.uuidString]
        case .refused(let notice): return ["outcome": "refused", "notice": name(notice)]
        case .superseded(let id):
          return [
            "outcome": "superseded", "meetingID": id.map { $0.uuidString as Any } ?? NSNull(),
          ]
        case .failed(let id): return ["outcome": "failed", "meetingID": id.uuidString]
        case .notIdle: return ["outcome": "notIdle"]
        }
      }
    }

    private static func encode(_ stage: MeetingTranscriptionJob.Stage?) -> Any {
      switch stage {
      case .transcribing(let track, let fraction)?:
        return [
          "name": "transcribing", "track": track.rawValue,
          "fraction": fraction.isFinite ? fraction : 0,
        ]
      case .findingSpeakers(let track)?:
        return ["name": "findingSpeakers", "track": track.rawValue]
      case .composing?:
        return ["name": "composing"]
      case nil:
        return NSNull()
      }
    }

    static func name(_ notice: MeetingCoordinator.Notice) -> String {
      switch notice {
      case .microphoneDenied: return "microphoneDenied"
      case .microphoneUnavailable: return "microphoneUnavailable"
      case .microphoneNotResponding: return "microphoneNotResponding"
      case .finishDictationFirst: return "finishDictationFirst"
      case .lowDisk: return "lowDisk"
      case .stoppedLowDisk: return "stoppedLowDisk"
      case .recordingStoppedFileError: return "recordingStoppedFileError"
      case .callSoundUnavailable: return "callSoundUnavailable"
      case .callSoundFailed: return "callSoundFailed"
      case .storageFailed: return "storageFailed"
      }
    }

    // MARK: - Arguments

    enum IDLookup {
      case success(UUID)
      case failure(Result)
    }

    static func meetingID(_ args: [String: Any], allowed: Set<String>) -> IDLookup {
      guard Set(args.keys).isSubset(of: allowed) else {
        return .failure(.failure(.badArgs, "unexpected argument"))
      }
      guard let raw = args["meetingID"] as? String, let id = UUID(uuidString: raw) else {
        return .failure(.failure(.badArgs, "meetingID must be a UUID string"))
      }
      return .success(id)
    }
  }
#endif
