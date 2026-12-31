import EnviousWisprAppKitTestSupport
import Foundation
import Observation
import Testing
import os

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprLLM
@testable import EnviousWisprStorage

/// #3972 R39, R46, R50, R54 (build chunk C13a): when these fail, a meeting gets no summary or
/// two, a summary overwrites the user's own text or describes a meeting that changed, a local
/// model runs beside dictation or a final pass, a deleted meeting is summarized, a quit loses
/// an owed summary, or `meeting.summary_finished` is sent zero or two times for one attempt.
@MainActor
@Suite("Meeting summary owner", .tags(.productOutcome, .localParallel), .timeLimit(.minutes(1)))
struct MeetingSummaryOwnerTests {
  static func eventually(
    _ label: String, _ condition: @escaping @MainActor () -> Bool,
    sourceLocation: SourceLocation = #_sourceLocation
  ) async {
    await MeetingCoordinatorTests.eventually(label, condition, sourceLocation: sourceLocation)
  }

  /// Everything the owner reads and sends, observable so `eventually` sees it change.
  @MainActor
  @Observable
  final class World {
    var enabled = true
    var provider: LLMProvider = .openAI
    var model = "gpt-4o-mini"
    var execution: MeetingSummary.Execution = .hosted
    var physicalMemoryBytes: UInt64 = 16 * (1 << 30)
    var unavailable: MeetingSummaryProviders.Unavailable?
    var isWaitingForDownload = false
    var window = MeetingSummary.Window(contextTokens: 128_000, outputReserveTokens: 1_500)
    /// #4353 D6: the cloud model list the owner reads, and each list `prepare` received.
    var cloudModelList: CloudModelList?
    var preparedLists: [CloudModelList?] = []
    /// When set, preparation waits for `releasePrepare()`.
    var holdPrepare = false
    @ObservationIgnored private var heldPrepare: CheckedContinuation<Void, Never>?
    private(set) var preparing = false

    func prepare() async {
      guard holdPrepare else { return }
      preparing = true
      await withCheckedContinuation { heldPrepare = $0 }
      preparing = false
    }

    func releasePrepare() {
      heldPrepare?.resume()
      heldPrepare = nil
    }
    var transcript = "You: we ship Friday"
    /// False: History cannot show the meeting now (its facts are not available).
    var visible = true
    /// #4148: the meeting is known and ready, but has no visible transcript text.
    var noWords = false
    var speakerNames = ["mic:you": "You"]
    /// #4286: what the summary is told about the meeting.
    var facts: MeetingPromptFacts?
    /// #3973 C2: the shown History row's transcript attempt.
    var transcriptAttemptID: UUID?
    var localTurn = true
    /// When set, replaces `localTurn` (production also waits for final-pass work).
    @ObservationIgnored var localTurnCheck: (@MainActor () -> Bool)?
    var finished: [MeetingSummaryFinishedTelemetry] = []
    var logs: [String] = []
    var shownLimits: [MeetingSummaryOwner.LimitFailure] = []
    @ObservationIgnored var limitIsCurrent: (@MainActor () -> Bool)?
    /// #4012: titles the owner handed to the coordinator, in order.
    var titles: [String] = []
    /// #5652: how many titles were set each time the meeting's note was said to be ready.
    var titlesAtContentReady: [Int] = []
    var calls: [String] = []
    /// When set, every call waits for `releaseCall()`.
    var holdCalls = false
    var answer = "## Overview\nShip Friday."
    /// Runs inside the call, before it answers.
    @ObservationIgnored var duringCall: (@MainActor () -> Void)?
    @ObservationIgnored private var heldCalls: [CheckedContinuation<Void, Never>] = []
    private(set) var callsWaiting = 0

    /// #4286: when true, the next call answers that its input was too long (once).
    var overflowNext = false
    /// #4353: errors the next calls throw, in order, after any hold (so a held call can fail
    /// once the test has changed the setting under it).
    @ObservationIgnored var callFailures: [Error] = []
    /// #4319: how often a prepared attempt's cleanup ran, and its borrow step's answers in
    /// order (nil: the attempt borrows nothing, as for every provider but EG-1).
    var finishes = 0
    /// When set, a prepared attempt's cleanup waits for `releaseFinish()`.
    var holdFinish = false
    @ObservationIgnored private var heldFinish: CheckedContinuation<Void, Never>?
    private(set) var finishWaiting = false
    /// #4319: when set, replaces the fake preparation (an engine under test prepares instead).
    @ObservationIgnored var prepareOverride:
      (
        @MainActor () -> Result<
          MeetingSummaryProviders.Prepared, MeetingSummaryProviders.Unavailable
        >
      )?

    func finishAttempt() async {
      finishes += 1
      guard holdFinish else { return }
      finishWaiting = true
      await withCheckedContinuation { heldFinish = $0 }
      finishWaiting = false
    }

    func releaseFinish() {
      heldFinish?.resume()
      heldFinish = nil
    }
    /// #3147 PR4A (D5): whether the route writes references, the sources it reads, and every
    /// reference document the owner saved (nil: it removed one).
    var referencing = false
    var sources: MeetingSummaryReferenceSources?
    var savedReferences: [MeetingSummaryDocument?] = []
    var beforeSaveReferences: (@MainActor () async -> Void)?
    var borrowAnswers: [MeetingSummaryProviders.BorrowOutcome]?
    var borrows = 0
    var artifactRevision: String?

    func call(_ prompt: String) async throws -> String {
      calls.append(prompt)
      if overflowNext {
        overflowNext = false
        throw LLMError.classified(.inputTooLong)
      }
      duringCall?()
      if holdCalls {
        callsWaiting += 1
        await withCheckedContinuation { heldCalls.append($0) }
        callsWaiting -= 1
      }
      if !callFailures.isEmpty { throw callFailures.removeFirst() }
      return answer
    }

    func releaseCall() {
      guard !heldCalls.isEmpty else { return }
      heldCalls.removeFirst().resume()
    }
  }

  @MainActor
  final class Rig {
    let root: URL
    let store: MeetingStore
    let documents: MeetingDocumentsOwner
    let lane = MeetingLocalModelLane()
    let world = World()
    lazy var owner = makeOwner()

    init() throws {
      root = TestTemporaryDirectory.url
        .appendingPathComponent("MeetingSummaryOwnerTests-\(UUID().uuidString)", isDirectory: true)
      store = MeetingStore(root: root)
      try store.prepareRoot()
      documents = Self.documents(store)
    }

    /// The same store, with other documents (a test's own debounce).
    init(sharing other: Rig, documents: MeetingDocumentsOwner) throws {
      root = other.root
      store = other.store
      self.documents = documents
    }

    static func documents(
      _ store: MeetingStore, debounce: @escaping @Sendable () async -> Void = {},
      afterGeneratedWrite: @escaping @MainActor () async -> Void = {}
    ) -> MeetingDocumentsOwner {
      MeetingDocumentsOwner(
        writer: MeetingFileWriter(store: store, writeRecord: { try $0.save($1) }),
        dependencies: .init(
          debounce: debounce, log: { _ in }, afterGeneratedWrite: afterGeneratedWrite))
    }

    /// A ready meeting on disk.
    func readyMeeting() throws -> UUID {
      var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
      try store.create(record)
      record.state = .ready
      try store.save(record)
      return record.id
    }

    func makeOwner(
      documents: MeetingDocumentsOwner? = nil,
      waitForDeadline: (@Sendable () async throws -> Void)? = nil
    ) -> MeetingSummaryOwner {
      let world = world
      return MeetingSummaryOwner(
        dependencies: .init(
          isEnabled: { world.enabled },
          selection: { (world.provider, world.model) },
          cloudModelList: { world.cloudModelList },
          prepare: { _, _, list in
            world.preparedLists.append(list)
            await world.prepare()
            if let prepareOverride = world.prepareOverride { return prepareOverride() }
            if let unavailable = world.unavailable { return .failure(unavailable) }
            let borrow: (@Sendable () async throws -> MeetingSummaryProviders.BorrowOutcome)? =
              world.borrowAnswers == nil
              ? nil
              : { @MainActor in
                world.borrows += 1
                guard let next = world.borrowAnswers?.first else { return .ready }
                world.borrowAnswers?.removeFirst()
                return next
              }
            return .success(
              MeetingSummaryProviders.Prepared(
                execution: world.execution, window: world.window,
                complete: { @MainActor _, prompt in try await world.call(prompt) },
                finish: { @MainActor in await world.finishAttempt() },
                borrow: borrow))
          },
          visibleTranscript: { _ in
            world.visible && !world.noWords
              ? .init(
                text: world.transcript, speakerNames: world.speakerNames,
                transcriptAttemptID: world.transcriptAttemptID) : nil
          },
          hasNoWords: { _ in world.visible && world.noWords },
          promptFacts: { _ in world.facts },
          isLocalTurn: { _ in world.localTurnCheck?() ?? world.localTurn },
          wakes: nil,
          emitFinished: { world.finished.append($0) },
          log: { world.logs.append($0) },
          presentLimit: { failure, isCurrent in
            world.shownLimits.append(failure)
            world.limitIsCurrent = isCurrent
          },
          assignTitle: { _, title in world.titles.append(title) },
          contentReady: { _ in world.titlesAtContentReady.append(world.titles.count) },
          referenceSources: { _ in world.sources },
          writesReferences: { _, _ in world.referencing },
          saveReferences: { _, document in
            await world.beforeSaveReferences?()
            world.savedReferences.append(document)
            return true
          },
          write: {
            transcript, notes, facts, window, timeout, references, admit, complete in
            try await MeetingSummary.write(
              transcript: transcript, notes: notes, facts: facts, window: window,
              callTimeoutSeconds: timeout, references: references,
              waitForDeadline: waitForDeadline, admit: admit, complete: complete)
          },
          artifactRevision: { _ in world.artifactRevision },
          isEGMWaitingForDownload: { world.isWaitingForDownload },
          physicalMemoryBytes: { world.physicalMemoryBytes }),
        documents: documents ?? self.documents, lane: lane)
    }

    func summaryOnDisk(_ id: UUID) -> String? {
      try? String(contentsOf: store.summaryURL(for: id), encoding: .utf8)
    }

    func preview(_ id: UUID) async throws -> MeetingSummaryOwner.Candidate {
      await MeetingSummaryOwnerTests.eventually("preview ready") {
        // The attempt also ends, so a Keep right after is not refused as still writing.
        if case .comparing = self.owner.previews[id] { return !self.owner.isWriting(id) }
        return false
      }
      guard case .comparing(let candidate) = owner.previews[id] else {
        throw CocoaError(.fileReadUnknown)
      }
      return candidate
    }

    func manifest(_ id: UUID) throws -> MeetingDocumentsManifest {
      try store.loadDocuments(meeting: id).manifest
    }
  }

  static func row(
    _ outcome: MeetingSummaryFinishedTelemetry.Outcome,
    _ kind: MeetingSummaryFinishedTelemetry.ProviderKind,
    provider: LLMProvider? = nil,
    fallback: MeetingSummaryFinishedTelemetry.Fallback? = nil,
    failureReason: MeetingSummaryFinishedTelemetry.FailureReason? = nil
  )
    -> MeetingSummaryFinishedTelemetry
  {
    let resolvedProvider = provider ?? (outcome == .noProvider ? .none : .openAI)
    return MeetingSummaryFinishedTelemetry(
      outcome: outcome, providerKind: kind, provider: resolvedProvider,
      fallback: fallback, failureReason: failureReason)
  }

  /// What the coordinator does at the ready barrier: decide, make an owed summary durable, then
  /// start it.
  static func schedule(_ rig: Rig, _ id: UUID) async -> MeetingEndedTelemetry.SummaryPlan {
    let plan = rig.owner.decide()
    if plan == .scheduled {
      await rig.documents.setSummaryPending(id, true)
      rig.owner.startOwed(id)
    }
    return plan
  }

  @Test("the decision at ready: off, no provider and cleanup models start nothing")
  func plans() throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.enabled = false
    #expect(rig.owner.decide() == .off)
    rig.world.enabled = true
    rig.world.provider = .none
    #expect(rig.owner.decide() == .noProvider)
    // #4443: native EG-M summarizes on 16 GB+ Macs and is unsupported below 16 GB;
    // retired EG-1, S1-mini and EG-1 through Ollama do not summarize.
    rig.world.provider = .egM
    rig.world.physicalMemoryBytes = 16 * (1 << 30)
    #expect(rig.owner.decide() == .scheduled)
    rig.world.physicalMemoryBytes = 8 * (1 << 30)
    #expect(rig.owner.decide() == .unsupported)
    rig.world.physicalMemoryBytes = 16 * (1 << 30)
    rig.world.provider = .egOne
    #expect(rig.owner.decide() == .unsupported)
    rig.world.provider = .s1Mini
    #expect(rig.owner.decide() == .unsupported)
    rig.world.provider = .ollama
    rig.world.model = "eg-1:q4"
    #expect(rig.owner.decide() == .unsupported)
    #expect(rig.owner.isWriting(id) == false)
    #expect(rig.world.finished.isEmpty, "no attempt, no row")
  }

  @Test("turning the setting off does not stop a summary already started, nor one owed at relaunch")
  func offAfterStart() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.holdCalls = true
    #expect(await Self.schedule(rig, id) == .scheduled)
    await Self.eventually("calling") { rig.world.callsWaiting == 1 }
    rig.world.enabled = false
    rig.world.releaseCall()
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.written, .hosted)])
    #expect(rig.world.logs == ["meeting summary finished outcome=written provider=hosted"])
    #expect(rig.summaryOnDisk(id) == "## Overview\nShip Friday.")

    // An owed summary found at relaunch with the setting off is still written.
    let owed = try rig.readyMeeting()
    rig.world.holdCalls = false
    await rig.documents.setSummaryPending(owed, true)
    let relaunched = rig.makeOwner(documents: Rig.documents(rig.store))
    await relaunched.resumeOwed(readyMeetingIDs: [owed])
    await Self.eventually("owed finished") { rig.world.finished.count == 2 }
    #expect(rig.summaryOnDisk(owed) == "## Overview\nShip Friday.")
    #expect(try rig.manifest(owed).summaryPending == nil)
  }

  @Test("a scheduled summary is written from what History shows, with its inputs, once")
  func written() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    #expect(await Self.schedule(rig, id) == .scheduled)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.written, .hosted)])
    #expect(rig.summaryOnDisk(id) == "## Overview\nShip Friday.")
    #expect(rig.world.calls.first?.contains("You: we ship Friday") == true)
    let manifest = try rig.manifest(id)
    #expect(manifest.summary?.origin == .generated)
    #expect(manifest.summaryPending == nil, "the attempt is over")
    let inputs = try #require(manifest.summary?.inputs)
    #expect(inputs.transcriptSHA256 == MeetingDocumentHash.sha256("You: we ship Friday"))
    #expect(inputs.providerID == "openAI")
    #expect(
      inputs.configurationSHA256
        == MeetingSummary.configurationFingerprint(provider: .openAI, model: "gpt-4o-mini"))
    #expect(inputs.speakerNamesSHA256 == MeetingSummaryOwner.speakerNamesSHA256(["mic:you": "You"]))
    #expect(rig.owner.activity[id] == nil)
  }

  @Test("#4012: the answer's Title line names the meeting and never reaches the saved summary")
  func aiTitle() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.answer = "Title: Friday launch plan\n## Overview\nShip Friday."
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.summaryOnDisk(id) == "## Overview\nShip Friday.")
    #expect(rig.world.titles == ["Friday launch plan"])
    // #5652: the note is made after the title, so it never has the old one.
    #expect(rig.world.titlesAtContentReady == [1])
  }

  /// #5652: when this fails, a note for an app that gets no summary never goes, or a note goes
  /// without the summary that the user asked for.
  @Test("work that ends without a summary looks at the note again, and a failure still holds it")
  func endWithoutSummary() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    #expect(rig.owner.noteHold(id) == nil)
    rig.world.holdCalls = true
    rig.world.callFailures = [LLMError.requestFailed("synthetic")]
    _ = await Self.schedule(rig, id)
    await Self.eventually("calling") { rig.world.callsWaiting == 1 }
    #expect(rig.owner.noteHold(id) == .working)
    #expect(rig.world.titlesAtContentReady.isEmpty)
    rig.world.releaseCall()
    await Self.eventually("ended") { rig.world.titlesAtContentReady.count == 1 }
    #expect(rig.owner.noteHold(id) == .failed)

    let compared = try rig.readyMeeting()
    _ = try rig.store.saveSummary("Mine.", origin: .userEdited, inputs: nil, meeting: compared)
    rig.world.holdCalls = false
    rig.owner.startPreview(
      compared,
      with: HistoryPolishChoice(provider: .claude, model: "claude-test", sendsTextOffMac: true))
    _ = try await rig.preview(compared)
    #expect(rig.owner.noteHold(compared) == .working, "the user has not chosen yet")
    rig.owner.discardPreview(compared)
    #expect(rig.owner.noteHold(compared) == nil)
    #expect(rig.world.titlesAtContentReady.count == 2)
  }

  /// #5652: when this fails, a note for an app that gets no summary does not go while the
  /// summary's model is still downloading.
  @Test("a summary that waits for its model stays owed, and the note is looked at again")
  func modelStillDownloads() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.provider = .egM
    rig.world.unavailable = .notReady
    rig.world.isWaitingForDownload = true
    rig.world.holdPrepare = true
    #expect(await Self.schedule(rig, id) == .scheduled)
    await Self.eventually("preparing") { rig.world.preparing }
    #expect(rig.owner.noteHold(id) == .working)
    #expect(rig.world.titlesAtContentReady.isEmpty)
    rig.world.releasePrepare()
    await Self.eventually("looked at again") { rig.world.titlesAtContentReady.count == 1 }
    #expect(rig.owner.noteHold(id) == nil)
    #expect(try rig.manifest(id).summaryPending == true)
    #expect(rig.world.finished.isEmpty)
  }

  @Test("#4012: an answer that is only a Title line keeps the summary saved before")
  func titleOnlyKeepsSummary() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    _ = await Self.schedule(rig, id)
    await Self.eventually("first") { rig.world.finished.count == 1 }
    #expect(rig.summaryOnDisk(id) == "## Overview\nShip Friday.")
    rig.world.answer = "Title: Launch planning"
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("second") { rig.world.finished.count == 2 }
    #expect(
      rig.world.logs == [
        "meeting summary finished outcome=written provider=hosted",
        "meeting summary finished outcome=failed provider=hosted reason=empty",
      ])
    #expect(rig.summaryOnDisk(id) == "## Overview\nShip Friday.")
    #expect(rig.world.titles.isEmpty)
  }

  @Test("#4012: with the summary setting off, Write again saves the summary but names nothing")
  func aiTitleNeedsTheSetting() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.enabled = false
    rig.world.answer = "Title: Friday launch plan\n## Overview\nShip Friday."
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.summaryOnDisk(id) == "## Overview\nShip Friday.")
    #expect(rig.world.titles.isEmpty)
  }

  @Test("the user's own summary is kept, and replaced only by a confirmed Write again")
  func userEditKept() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    _ = try rig.store.saveSummary("My own words", origin: .userEdited, inputs: nil, meeting: id)
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.stale, .hosted)])
    #expect(rig.summaryOnDisk(id) == "My own words")
    #expect(try rig.manifest(id).summaryPending == nil)

    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("second") { rig.world.finished.count == 2 }
    #expect(rig.summaryOnDisk(id) == "My own words", "an unconfirmed Write again keeps it")

    rig.owner.writeAgain(id, replacing: MeetingDocumentHash.sha256("My own words"))
    await Self.eventually("third") { rig.world.finished.count == 3 }
    #expect(rig.world.finished.last == Self.row(.written, .hosted))
    #expect(rig.summaryOnDisk(id) == "## Overview\nShip Friday.")
  }

  @Test("the manual summary preview leaves the edited original untouched until Keep new")
  func manualSummaryPreservesTheOriginalUntilKept() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    _ = try rig.store.saveSummary("My own summary.", origin: .userEdited, inputs: nil, meeting: id)
    let choice = HistoryPolishChoice(provider: .claude, model: "claude-test", sendsTextOffMac: true)
    rig.owner.startPreview(id, with: choice)
    let preview = try await rig.preview(id)
    #expect(preview.current == "My own summary.")
    #expect(rig.summaryOnDisk(id) == preview.current)
    #expect(try rig.manifest(id).summaryPending == nil)
    rig.owner.discardPreview(id)
    #expect(rig.summaryOnDisk(id) == "My own summary.")

    rig.owner.startPreview(id, with: choice)
    let keep = try await rig.preview(id)
    rig.world.provider = .openAI
    rig.world.model = "a-different-default"
    #expect(await rig.owner.keepPreview(id, candidateID: keep.id))
    #expect(rig.summaryOnDisk(id) == keep.text)
    #expect(try rig.manifest(id).summary?.writer == .model)
    #expect(try rig.manifest(id).summary?.inputs?.modelOverride?.model == choice.model)
    #expect(rig.owner.isOutOfDate(id) == false)
    #expect(rig.world.titles.isEmpty)
  }

  @Test(
    "a newer summary on disk wins against a first summary still being written, keeping the owed mark"
  )
  func manualSummaryRefusesANewerSave() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    let choice = HistoryPolishChoice(provider: .claude, model: "claude-test", sendsTextOffMac: true)
    rig.world.holdCalls = true
    rig.owner.startPreview(id, with: choice)
    await Self.eventually("calling") { rig.world.callsWaiting == 1 }
    _ = try rig.store.saveSummary("A newer summary.", origin: .userEdited, inputs: nil, meeting: id)
    await rig.documents.load(id)
    _ = try rig.store.setSummaryPending(true, meeting: id)
    rig.world.releaseCall()
    await Self.eventually("attempt ended") { !rig.owner.isWriting(id) }

    #expect(rig.summaryOnDisk(id) == "A newer summary.")
    #expect(try rig.manifest(id).summaryPending == true)
  }

  /// #4703 M1: when this fails, a History meeting page shows another meeting's "Saving…" or
  /// "The saved summary changed.", or keeps that warning after a successful Keep or a new preview.
  @Test("the meeting page's Keep busy and refusal belong to the meeting they happened on")
  func pageKeepStateIsPerMeeting() async throws {
    let base = try Rig()
    // Parks a Keep's save after its store write, so a page reset lands while it is in flight.
    // Once opened it stays open, so the parked Keep runs first.
    let gate = MeetingDocumentsOwnerTests.DebounceGate()
    defer { gate.open() }
    let rig = try Rig(
      sharing: base,
      documents: Rig.documents(base.store, afterGeneratedWrite: { await gate.wait() }))
    let kept = try rig.readyMeeting()
    let refused = try rig.readyMeeting()
    let choice = HistoryPolishChoice(provider: .claude, model: "claude-test", sendsTextOffMac: true)
    let page = MeetingSummaryEditState()
    // #4719: with no saved summary a new one is kept at once; these test the comparison's Keep.
    for id in [kept, refused] {
      _ = try rig.store.saveSummary("Saved before.", origin: .userEdited, inputs: nil, meeting: id)
      await rig.documents.load(id)
    }

    page.beginPreview(choice, meetingID: kept, summaries: rig.owner)
    let candidate = try await rig.preview(kept)
    page.keep(candidateID: UUID(), meetingID: kept, summaries: rig.owner)
    await Self.eventually("wrong-candidate Keep settled") { !page.isKeeping(kept) }
    #expect(page.keepFailed(kept))
    #expect(!page.keepFailed(refused), "another meeting never shows this meeting's refusal")
    // No preview on this meeting, so the owner refuses before the gate.
    page.keep(candidateID: UUID(), meetingID: refused, summaries: rig.owner)
    await Self.eventually("other meeting's refused Keep settled") { !page.isKeeping(refused) }
    #expect(page.keepFailed(refused))

    page.keep(candidateID: candidate.id, meetingID: kept, summaries: rig.owner)
    await Self.eventually("Keep parked after its write") { gate.waiting == 1 }
    page.reset()
    #expect(page.isKeeping(kept), "a page reset keeps the saving meeting's Saving…")
    #expect(!page.isKeeping(refused), "another meeting never shows this meeting's Saving…")
    gate.open()
    await Self.eventually("Keep settled") { !page.isKeeping(kept) }
    #expect(!page.keepFailed(kept), "a successful Keep clears that meeting's refusal")
    #expect(rig.summaryOnDisk(kept) == candidate.text)
    #expect(page.keepFailed(refused), "a Keep on one meeting leaves another meeting's refusal")

    page.beginPreview(choice, meetingID: refused, summaries: rig.owner)
    let stale = try await rig.preview(refused)
    _ = try rig.store.saveSummary(
      "A newer summary.", origin: .userEdited, inputs: nil, meeting: refused)
    page.keep(candidateID: stale.id, meetingID: refused, summaries: rig.owner)
    #expect(page.isKeeping(refused))
    #expect(!page.isKeeping(kept))
    await Self.eventually("refused Keep settled") { !page.isKeeping(refused) }
    #expect(page.keepFailed(refused))
    #expect(!page.keepFailed(kept))

    page.beginPreview(choice, meetingID: refused, summaries: rig.owner)
    #expect(!page.keepFailed(refused), "a new preview clears the refusal")
    page.discardPreview(refused, summaries: rig.owner)
    #expect(rig.owner.previews[refused] == nil)
  }

  /// #4719: when this fails, writing a meeting's first summary opens a comparison against "No
  /// summary yet", or a summary is saved over an existing one (even one the user emptied)
  /// without Keep new.
  @Test("a first summary is kept at once; a summary that replaces one waits for Keep new")
  func firstSummaryIsKeptWithoutComparing() async throws {
    let rig = try Rig()
    let first = try rig.readyMeeting()
    let replaced = try rig.readyMeeting()
    let emptied = try rig.readyMeeting()
    _ = try rig.store.saveSummary(
      "My own summary.", origin: .userEdited, inputs: nil, meeting: replaced)
    _ = try rig.store.saveSummary("", origin: .userEdited, inputs: nil, meeting: emptied)
    let choice = HistoryPolishChoice(provider: .claude, model: "claude-test", sendsTextOffMac: true)

    rig.owner.startPreview(first, with: choice)
    // `eventually` re-checks on observable changes, so it waits on the owner, then reads disk.
    await Self.eventually("first summary kept") {
      rig.owner.previews[first] == nil && !rig.owner.savingFirst.contains(first)
        && !rig.owner.isWriting(first)
    }
    #expect(rig.summaryOnDisk(first) == "## Overview\nShip Friday.")
    #expect(try rig.manifest(first).summary?.inputs?.modelOverride?.model == choice.model)
    #expect(!rig.owner.firstSaveRefused.contains(first))

    for id in [replaced, emptied] {
      let before = rig.summaryOnDisk(id)
      rig.owner.startPreview(id, with: choice)
      let candidate = try await rig.preview(id)
      #expect(!candidate.replacesNoSummary)
      #expect(rig.summaryOnDisk(id) == before, "a saved summary is replaced only by Keep new")
      #expect(!rig.owner.savingFirst.contains(id))
    }
  }

  /// #4724: when this fails, the new-summary notice says it waits for dictation while a hosted
  /// model only prepares, or says it writes while a model on this Mac waits its turn.
  @Test("only an attempt queued for a model on this Mac reads as waiting its turn")
  func waitingMeansQueuedLocally() async throws {
    let rig = try Rig()
    let hosted = try rig.readyMeeting()
    let choice = HistoryPolishChoice(provider: .claude, model: "claude-test", sendsTextOffMac: true)
    rig.world.holdPrepare = true
    defer {
      rig.world.holdPrepare = false
      rig.world.releasePrepare()
    }
    rig.owner.startPreview(hosted, with: choice)
    await Self.eventually("preparing") { rig.world.preparing }
    #expect(rig.owner.activity[hosted] == .waiting)
    #expect(!rig.owner.waitsForLocalTurn(hosted), "preparing is not waiting for a turn")
    rig.world.holdPrepare = false
    rig.world.releasePrepare()
    await Self.eventually("hosted ended") { !rig.owner.isWriting(hosted) }

    let first = try rig.readyMeeting()
    let second = try rig.readyMeeting()
    rig.world.execution = .local
    rig.world.borrowAnswers = []
    rig.world.holdCalls = true
    defer {
      rig.world.holdCalls = false
      rig.world.releaseCall()
      rig.world.releaseCall()
    }
    rig.owner.startPreview(first, with: choice)
    await Self.eventually("first calling") { rig.world.callsWaiting == 1 }
    rig.owner.startPreview(second, with: choice)
    await Self.eventually("second queued") { rig.owner.waitsForLocalTurn(second) }
    #expect(!rig.owner.waitsForLocalTurn(first), "the call that runs is not waiting")
  }

  /// #4722: when this fails, Keep new clicked while the model still cleans up closes the
  /// comparison and saves nothing.
  @Test("the comparison opens once the attempt has ended, so Keep new is never refused as writing")
  func comparisonWaitsForCleanup() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    _ = try rig.store.saveSummary("My own summary.", origin: .userEdited, inputs: nil, meeting: id)
    let choice = HistoryPolishChoice(provider: .claude, model: "claude-test", sendsTextOffMac: true)
    rig.world.holdFinish = true
    defer {
      rig.world.holdFinish = false
      rig.world.releaseFinish()
    }
    rig.owner.startPreview(id, with: choice)
    await Self.eventually("cleaning up") { rig.world.finishWaiting }
    guard case .generating? = rig.owner.previews[id] else {
      Issue.record("the comparison must not open while the attempt is still ending")
      return
    }
    rig.world.holdFinish = false
    rig.world.releaseFinish()
    let candidate = try await rig.preview(id)
    #expect(rig.world.titlesAtContentReady.isEmpty)
    #expect(await rig.owner.keepPreview(id, candidateID: candidate.id))
    #expect(rig.summaryOnDisk(id) == candidate.text)
    #expect(rig.world.titlesAtContentReady == [0], "a kept summary makes the note ready too")

    // The meeting changes during cleanup: no comparison of a stale summary opens.
    rig.world.holdFinish = true
    rig.owner.startPreview(id, with: choice)
    await Self.eventually("cleaning up again") { rig.world.finishWaiting }
    rig.world.speakerNames = ["mic:you": "Priya"]
    rig.world.holdFinish = false
    rig.world.releaseFinish()
    await Self.eventually("stale attempt ended") { !rig.owner.isWriting(id) }
    guard case .failed? = rig.owner.previews[id] else {
      Issue.record("a meeting changed during cleanup must not open a comparison")
      return
    }
    #expect(rig.summaryOnDisk(id) == candidate.text)
  }

  /// #4719: when this fails, clicking Back while a first summary is written loses it, or closing
  /// the page keeps a replacement summary nobody chose.
  @Test("closing the page keeps writing a first summary and drops a replacement")
  func closingThePageKeepsAFirstSummary() async throws {
    let rig = try Rig()
    let first = try rig.readyMeeting()
    let replaced = try rig.readyMeeting()
    _ = try rig.store.saveSummary(
      "My own summary.", origin: .userEdited, inputs: nil, meeting: replaced)
    await rig.documents.load(replaced)
    let choice = HistoryPolishChoice(provider: .claude, model: "claude-test", sendsTextOffMac: true)
    rig.world.holdCalls = true

    rig.owner.startPreview(first, with: choice)
    await Self.eventually("first calling") { rig.world.callsWaiting == 1 }
    rig.owner.closePreview(first)
    rig.world.releaseCall()
    await Self.eventually("first summary kept after the page closed") {
      rig.owner.previews[first] == nil && !rig.owner.savingFirst.contains(first)
        && !rig.owner.isWriting(first)
    }
    #expect(rig.summaryOnDisk(first) == "## Overview\nShip Friday.")

    rig.owner.startPreview(replaced, with: choice)
    await Self.eventually("replacement calling") { rig.world.callsWaiting == 1 }
    rig.owner.closePreview(replaced)
    #expect(rig.owner.previews[replaced] == nil)
    rig.world.releaseCall()
    await Self.eventually("replacement ended") { !rig.owner.isWriting(replaced) }
    #expect(rig.summaryOnDisk(replaced) == "My own summary.")
    rig.world.holdCalls = false

    // Closed after the summary was written, while the attempt still cleans up: still kept.
    let late = try rig.readyMeeting()
    rig.world.holdFinish = true
    rig.owner.startPreview(late, with: choice)
    await Self.eventually("cleaning up") { rig.world.finishWaiting }
    rig.owner.closePreview(late)
    rig.world.holdFinish = false
    rig.world.releaseFinish()
    await Self.eventually("late first summary kept") {
      rig.owner.previews[late] == nil && !rig.owner.savingFirst.contains(late)
        && !rig.owner.isWriting(late)
    }
    #expect(rig.summaryOnDisk(late) == "## Overview\nShip Friday.")

    // Closed before the meeting's documents were read: nothing says it is a first summary, so
    // the new summary is dropped as Cancel does, and no failure waits on the page.
    let unread = try rig.readyMeeting()
    rig.world.holdPrepare = true
    rig.owner.startPreview(unread, with: choice)
    await Self.eventually("preparing") { rig.world.preparing }
    rig.owner.closePreview(unread)
    #expect(rig.owner.previews[unread] == nil)
    rig.world.holdPrepare = false
    rig.world.releasePrepare()
    await Self.eventually("unread attempt ended") { !rig.owner.isWriting(unread) }
    #expect(rig.owner.previews[unread] == nil)
    #expect(rig.summaryOnDisk(unread) == nil)

    // Documents read and no summary: a first summary closed before its model starts is kept.
    let read = try rig.readyMeeting()
    await rig.documents.load(read)
    rig.world.holdPrepare = true
    rig.owner.startPreview(read, with: choice)
    await Self.eventually("preparing the read meeting") { rig.world.preparing }
    rig.owner.closePreview(read)
    rig.world.holdPrepare = false
    rig.world.releasePrepare()
    await Self.eventually("read first summary kept") {
      rig.owner.previews[read] == nil && !rig.owner.savingFirst.contains(read)
        && !rig.owner.isWriting(read)
    }
    #expect(rig.summaryOnDisk(read) == "## Overview\nShip Friday.")
  }

  @Test("a meeting that changes while its summary is written keeps no stale answer")
  func staleAnswer() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.duringCall = { rig.world.speakerNames = ["mic:you": "Priya"] }
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.stale, .hosted)])
    #expect(rig.summaryOnDisk(id) == nil)
    #expect(try rig.manifest(id).summaryPending == nil)
    #expect(try rig.manifest(id).summaryMissed == true, "the meeting's note waits for the user")

    rig.world.duringCall = nil
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("written") { rig.world.finished.count == 2 }
    #expect(rig.summaryOnDisk(id) != nil)
    #expect(try rig.manifest(id).summaryMissed == nil)
  }

  static let acmeFacts = MeetingPromptFacts(
    startedAt: Date(timeIntervalSinceReferenceDate: 815_000_000), recordedDurationMs: 2_700_000,
    callAppName: "Zoom", calendarTitle: "Acme renewal",
    participants: MeetingParticipants.resolve(attendees: [
      AttendeeFact(
        name: "Dana Lee", email: "dana@acme.com", role: .required, status: .accepted,
        isSelf: false, isOrganizer: true)
    ]))

  @Test("#4286: the summary is told the meeting facts and records their fingerprint")
  func factsSentAndFingerprinted() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.facts = Self.acmeFacts
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.written, .hosted)])
    let block = MeetingSummary.factsBlock(Self.acmeFacts)
    #expect(rig.world.calls.first?.contains(block) == true)
    #expect(rig.world.calls.first?.contains("Dana Lee (acme.com, organizer)") == true)
    let inputs = try #require(try rig.manifest(id).summary?.inputs)
    #expect(inputs.contextSHA256 == MeetingDocumentHash.sha256(block))
    #expect(rig.owner.isOutOfDate(id) == false)

    rig.world.facts?.calendarTitle = "Acme renewal (moved)"
    #expect(rig.owner.isOutOfDate(id), "a changed fact makes the summary out of date")
  }

  @Test(
    "#4286: without facts nothing is fingerprinted, and facts arriving later make it out of date")
  func noFactsThenFacts() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(try rig.manifest(id).summary?.inputs?.contextSHA256 == nil)
    #expect(rig.world.calls.first?.contains("Meeting facts") == false)
    #expect(rig.owner.isOutOfDate(id) == false)
    rig.world.facts = Self.acmeFacts
    #expect(rig.owner.isOutOfDate(id))
  }

  @Test("#4286: facts that change while the summary is written keep no stale answer")
  func factsChangeDuringCall() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.facts = Self.acmeFacts
    rig.world.duringCall = { rig.world.facts?.calendarTitle = "Other meeting" }
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.stale, .hosted)])
    #expect(rig.summaryOnDisk(id) == nil)
  }

  @Test(
    "#4286: at a 4,096-token window the saved fingerprint is of the exact block sent, also after a re-plan"
  )
  func smallWindowHashMatchesSent() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.window = MeetingSummary.Window(
      contextTokens: 4_096, outputReserveTokens: MeetingSummary.outputTokens)
    rig.world.execution = .local
    var facts = Self.acmeFacts
    facts.participants = MeetingParticipants.resolve(
      attendees: (1...6).map {
        AttendeeFact(
          name: "Person \($0)", email: "p\($0)@acme.com", role: .required, status: .accepted,
          isSelf: false, isOrganizer: false)
      })
    rig.world.facts = facts
    rig.world.overflowNext = true
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.written, .local)])
    let block = MeetingSummary.factsBlock(facts)
    #expect(rig.world.calls.count == 2, "the estimate call, then the byte re-plan")
    #expect(rig.world.calls.allSatisfy { $0.contains(block) })
    let inputs = try #require(try rig.manifest(id).summary?.inputs)
    #expect(inputs.contextSHA256 == MeetingDocumentHash.sha256(block))
  }

  @Test(
    "#4286: a block too long for a 4,096-token byte re-plan fails the summary, never drops the facts"
  )
  func smallWindowFactsTooLongFails() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.window = MeetingSummary.Window(
      contextTokens: 4_096, outputReserveTokens: MeetingSummary.outputTokens)
    rig.world.execution = .local
    var facts = Self.acmeFacts
    facts.participants = MeetingParticipants.resolve(
      attendees: (1...25).map {
        AttendeeFact(
          name: "Participant Number \($0)", email: "participant.\($0)@example.org",
          role: .required, status: .accepted, isSelf: false, isOrganizer: false)
      })
    rig.world.facts = facts
    rig.world.overflowNext = true
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.calls.count == 1, "the byte plan was refused before any call")
    #expect(rig.world.calls.first?.contains(MeetingSummary.factsBlock(facts)) == true)
    #expect(rig.summaryOnDisk(id) == nil)
    #expect(rig.owner.activity[id] == .failed(.notForSummaries))
  }

  @Test("#4286: a summary the user wrote is not made out of date by facts")
  func userSummaryIgnoresFacts() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    try #require(await rig.documents.load(id))
    rig.documents.setSummary(id, "My own summary")
    #expect(await rig.documents.flushSummary(id))
    rig.world.facts = Self.acmeFacts
    #expect(rig.owner.isOutOfDate(id) == false)
  }

  @Test("a local model waits for its turn and holds the lane only while it calls")
  func localTurn() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.execution = .local
    rig.world.localTurn = false
    rig.world.holdCalls = true
    _ = await Self.schedule(rig, id)
    await Self.eventually("waiting") { rig.lane.summaryWaiting == 1 }
    #expect(rig.owner.activity[id] == .waiting)
    #expect(rig.world.calls.isEmpty, "no call while dictation or meeting work has the turn")
    #expect(rig.lane.summaryActive, "previews give way to a waiting summary")
    #expect(rig.lane.summaryCallRunning == false, "a final pass may still run")

    rig.world.localTurn = true
    await Self.eventually("calling") { rig.world.callsWaiting == 1 }
    #expect(rig.lane.summaryCallRunning)
    #expect(rig.owner.activity[id] == .writing)
    rig.world.releaseCall()
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.written, .local)])
    #expect(rig.lane.summaryCallRunning == false)
    #expect(rig.lane.summaryActive == false)
  }

  /// #4287: dictation's Ollama eviction must not unload the model a summary call is using.
  @Test("a running local Ollama call pins its own model until the call physically ends")
  func runningOllamaCallPinsItsModel() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.provider = .ollama
    rig.world.model = "mistral"
    rig.world.execution = .local
    rig.world.localTurn = false
    rig.world.holdCalls = true
    _ = await Self.schedule(rig, id)
    await Self.eventually("waiting") { rig.lane.summaryWaiting == 1 }
    #expect(rig.owner.summaryPinnedOllamaModel == nil, "waiting for a turn pins nothing")

    rig.world.localTurn = true
    await Self.eventually("calling") { rig.world.callsWaiting == 1 }
    #expect(rig.owner.summaryPinnedOllamaModel == "mistral")
    rig.world.model = "llama3"
    #expect(
      rig.owner.summaryPinnedOllamaModel == "mistral", "the attempt's own model, not the setting")

    rig.world.releaseCall()
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.owner.summaryPinnedOllamaModel == nil)
  }

  // MARK: - Ollama demand and use (#3853, #4360)

  /// What the owner tells `PipelineSettingsSync` about Ollama models, in order: a model name when
  /// a local attempt reaches the queue for it, nil when an attempt's demand ends.
  @MainActor final class OllamaHookLog { var events: [String?] = [] }

  static func ollamaRig(
    provider: LLMProvider = .ollama, model: String = "mistral",
    execution: MeetingSummary.Execution = .local
  ) throws -> (Rig, UUID, OllamaHookLog) {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    let log = OllamaHookLog()
    rig.owner.onOllamaSummaryWorkChanged = { log.events.append($0) }
    rig.world.provider = provider
    rig.world.model = model
    rig.world.execution = execution
    return (rig, id, log)
  }

  @Test("a local Ollama summary demands its model from start to end and reports its use once")
  func localOllamaDemandAndUse() async throws {
    let (rig, id, log) = try Self.ollamaRig()
    rig.world.holdCalls = true
    _ = await Self.schedule(rig, id)
    #expect(rig.owner.ollamaSummaryDemand == ["mistral"])
    await Self.eventually("calling") { rig.world.callsWaiting == 1 }
    #expect(log.events == ["mistral"])

    rig.world.holdFinish = true
    defer {
      rig.world.holdFinish = false
      rig.world.releaseFinish()
    }
    rig.world.releaseCall()
    await Self.eventually("prepared cleanup held") { rig.world.finishWaiting }
    #expect(rig.owner.ollamaSummaryDemand == ["mistral"], "still demanded until the attempt ends")
    #expect(log.events == ["mistral"])
    rig.world.holdFinish = false
    rig.world.releaseFinish()
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished.map(\.outcome) == [.written])
    #expect(rig.owner.ollamaSummaryDemand.isEmpty)
    #expect(log.events == ["mistral", nil])
  }

  @Test("a hosted Ollama summary demands its model but never reports local use")
  func hostedOllamaDemandOnly() async throws {
    let (rig, id, log) = try Self.ollamaRig(execution: .hosted)
    rig.world.holdCalls = true
    _ = await Self.schedule(rig, id)
    await Self.eventually("calling") { rig.world.callsWaiting == 1 }
    #expect(rig.owner.ollamaSummaryDemand == ["mistral"])
    #expect(log.events.isEmpty)

    rig.world.releaseCall()
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.owner.ollamaSummaryDemand.isEmpty)
    #expect(log.events == [nil])
  }

  @Test("a local Apple Intelligence summary registers no Ollama demand and reports nothing")
  func appleIntelligenceHasNoOllamaDemand() async throws {
    let (rig, id, log) = try Self.ollamaRig(provider: .appleIntelligence, model: "apple")
    rig.world.holdCalls = true
    _ = await Self.schedule(rig, id)
    await Self.eventually("calling") { rig.world.callsWaiting == 1 }
    #expect(rig.owner.ollamaSummaryDemand.isEmpty)

    rig.world.releaseCall()
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(log.events.isEmpty)
  }

  @Test("a summary whose model preparation fails still clears its demand")
  func preparationFailureClearsDemand() async throws {
    let (rig, id, log) = try Self.ollamaRig()
    rig.world.unavailable = .notReady
    _ = await Self.schedule(rig, id)
    #expect(rig.owner.ollamaSummaryDemand == ["mistral"], "registered at start")
    await Self.eventually("settled") { rig.world.finished.count == 1 }
    #expect(rig.owner.ollamaSummaryDemand.isEmpty)
    #expect(log.events == [nil], "no local use: the model was never reached")
  }

  @Test("a summary that cannot write its owed mark still clears its demand")
  func owedMarkFailureClearsDemand() async throws {
    let (rig, _, log) = try Self.ollamaRig()
    let missingID = UUID()
    rig.owner.writeAgain(missingID, replacing: nil)
    #expect(rig.owner.ollamaSummaryDemand == ["mistral"])
    await Self.eventually("demand cleared") { rig.owner.ollamaSummaryDemand.isEmpty }
    #expect(log.events == [nil])
    #expect(rig.owner.activity[missingID] == .failed(.storageFailed))
    #expect(rig.world.preparedLists.isEmpty, "failed before preparation")
  }

  @Test("a cancelled local summary waiting for its turn clears its demand")
  func cancelledSummaryClearsDemand() async throws {
    let (rig, id, log) = try Self.ollamaRig()
    rig.world.localTurn = false
    _ = await Self.schedule(rig, id)
    await Self.eventually("waiting") { rig.lane.summaryWaiting == 1 }
    #expect(log.events == ["mistral"], "queued: it may load the model once it runs")

    await rig.owner.cancelAndWait(id)
    #expect(rig.owner.ollamaSummaryDemand.isEmpty)
    #expect(log.events == ["mistral", nil])
  }

  @Test("a replacement's demand is registered before the replaced attempt exits")
  func replacementDemandHasNoGap() async throws {
    let (rig, id, log) = try Self.ollamaRig()
    rig.world.localTurn = false
    _ = await Self.schedule(rig, id)
    await Self.eventually("waiting") { rig.lane.summaryWaiting == 1 }

    rig.world.holdPrepare = true
    defer {
      rig.world.holdPrepare = false
      rig.world.releasePrepare()
    }
    rig.world.model = "llama3"
    rig.owner.writeAgain(id, replacing: nil)
    #expect(
      rig.owner.ollamaSummaryDemand == ["mistral", "llama3"],
      "both demanded synchronously: no moment in which neither model is needed")

    // The setting changes again: a second read of it in `run` would be caught here.
    rig.world.model = "qwen3"
    await Self.eventually("old attempt ended while the replacement prepares") {
      rig.world.preparing && rig.owner.ollamaSummaryDemand == ["llama3"]
    }
    #expect(log.events == ["mistral", nil])

    rig.world.model = "llama3"
    rig.world.localTurn = true
    rig.world.holdPrepare = false
    rig.world.releasePrepare()
    await Self.eventually("both ended") { rig.owner.ollamaSummaryDemand.isEmpty }
    #expect(log.events == ["mistral", nil, "llama3", nil])
  }

  @Test("a preview demands and reports the model it was asked to use, not the setting")
  func previewDemandsItsOwnModel() async throws {
    let (rig, id, log) = try Self.ollamaRig(provider: .openAI, model: "gpt-4o-mini")
    rig.world.execution = .local
    rig.world.localTurn = false
    rig.owner.startPreview(id, with: HistoryPolishChoice(provider: .ollama, model: "qwen3"))
    #expect(rig.owner.ollamaSummaryDemand == ["qwen3"])
    await Self.eventually("waiting") { rig.lane.summaryWaiting == 1 }
    #expect(log.events == ["qwen3"])

    await rig.owner.cancelAndWait(id)
    #expect(rig.owner.ollamaSummaryDemand.isEmpty)
    #expect(log.events == ["qwen3", nil])
  }

  @Test(
    "a local Ollama call's end asks for the deferred eviction once; a local Apple call does not")
  func releaseRetriesDeferredEviction() async throws {
    for (provider, expected) in [(LLMProvider.ollama, 1), (.appleIntelligence, 0)] {
      let rig = try Rig()
      let id = try rig.readyMeeting()
      var releases = 0
      rig.owner.onOllamaModelReleased = { releases += 1 }
      rig.world.provider = provider
      rig.world.model = "mistral"
      rig.world.execution = .local
      rig.world.holdCalls = true
      _ = await Self.schedule(rig, id)
      await Self.eventually("calling") { rig.world.callsWaiting == 1 }
      #expect(releases == 0, "nothing is released while the call runs")
      rig.world.releaseCall()
      await Self.eventually("finished") { rig.world.finished.count == 1 }
      #expect(releases == expected, "\(provider)")
    }
  }

  @Test("hosted Ollama and local non-Ollama calls pin no Ollama model")
  func onlyLocalOllamaPins() async throws {
    for (provider, execution) in [
      (LLMProvider.ollama, MeetingSummary.Execution.hosted), (.appleIntelligence, .local),
    ] {
      let rig = try Rig()
      let id = try rig.readyMeeting()
      rig.world.provider = provider
      rig.world.model = "mistral"
      rig.world.execution = execution
      rig.world.holdCalls = true
      _ = await Self.schedule(rig, id)
      await Self.eventually("calling") { rig.world.callsWaiting == 1 }
      #expect(rig.owner.summaryPinnedOllamaModel == nil, "\(provider) \(execution)")
      rig.world.releaseCall()
      await Self.eventually("finished") { rig.world.finished.count == 1 }
    }
  }

  /// #4287 PR 3: a dictation on the same local engine skips polish only while this reports it.
  @Test(
    "the running local summary engine is reported from admission to the call's end, never for hosted"
  )
  func runningLocalSummaryProviderLifetime() async throws {
    for (provider, execution, expected) in [
      (
        LLMProvider.appleIntelligence, MeetingSummary.Execution.local, LLMProvider.appleIntelligence
      ),
      (.ollama, .local, .ollama), (.ollama, .hosted, nil), (.openAI, .hosted, nil),
    ] as [(LLMProvider, MeetingSummary.Execution, LLMProvider?)] {
      let rig = try Rig()
      let id = try rig.readyMeeting()
      rig.world.provider = provider
      rig.world.model = "m"
      rig.world.execution = execution
      rig.world.localTurn = false
      rig.world.holdCalls = true
      _ = await Self.schedule(rig, id)
      if execution == .local {
        await Self.eventually("waiting") { rig.lane.summaryWaiting == 1 }
        #expect(
          rig.owner.runningLocalSummaryProvider == nil, "\(provider): waiting reports nothing")
        rig.world.localTurn = true
      }
      await Self.eventually("calling") { rig.world.callsWaiting == 1 }
      #expect(rig.owner.runningLocalSummaryProvider == expected, "\(provider) \(execution)")
      rig.world.provider = .claude
      #expect(
        rig.owner.runningLocalSummaryProvider == expected,
        "\(provider): the attempt's own, not the setting")
      rig.world.releaseCall()
      await Self.eventually("finished") { rig.world.finished.count == 1 }
      #expect(
        rig.owner.runningLocalSummaryProvider == nil, "\(provider): cleared at the call's end")
    }
  }

  @Test("a deleted meeting's call keeps its pin until the call ends, then releases it")
  func cancelledCallReleasesPinAtItsEnd() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.provider = .ollama
    rig.world.model = "mistral"
    rig.world.execution = .local
    rig.world.holdCalls = true
    _ = await Self.schedule(rig, id)
    await Self.eventually("calling") { rig.world.callsWaiting == 1 }
    rig.documents.forget(id)
    let deletion = Task { await rig.owner.cancelAndWait(id) }
    // `cancelAndWait` clears the activity and cancels the attempt in one main-actor step.
    await Self.eventually("cancelling") { rig.owner.activity[id] == nil }
    #expect(rig.world.callsWaiting == 1, "the cancelled call is still physically running")
    #expect(rig.owner.summaryPinnedOllamaModel == "mistral", "the call still runs")
    rig.world.releaseCall()
    await deletion.value
    await Self.eventually("released") { rig.owner.summaryPinnedOllamaModel == nil }
  }

  @Test("local summaries run one after another")
  func localOneAtATime() async throws {
    let rig = try Rig()
    let first = try rig.readyMeeting()
    let second = try rig.readyMeeting()
    rig.world.execution = .local
    rig.world.holdCalls = true
    _ = await Self.schedule(rig, first)
    _ = await Self.schedule(rig, second)
    await Self.eventually("first calling") { rig.world.callsWaiting == 1 }
    #expect(rig.world.calls.count == 1, "the second waits for the whole first summary")
    #expect(rig.lane.summaryWaiting == 2)
    rig.world.releaseCall()
    await Self.eventually("second calling") {
      rig.world.calls.count == 2 && rig.world.callsWaiting == 1
    }
    rig.world.releaseCall()
    await Self.eventually("both") { rig.world.finished.count == 2 }
    #expect(rig.lane.summaryWaiting == 0)
  }

  // MARK: - #4319: a prepared attempt's cleanup runs exactly once, and a borrow can wait

  @Test("cleanup runs once after a written summary, local and hosted")
  func finishOnceWhenWritten() async throws {
    for execution in [MeetingSummary.Execution.local, .hosted] {
      let rig = try Rig()
      let id = try rig.readyMeeting()
      rig.world.execution = execution
      _ = await Self.schedule(rig, id)
      await Self.eventually("finished") { rig.world.finished.count == 1 }
      #expect(rig.world.finished == [Self.row(.written, execution == .local ? .local : .hosted)])
      await Self.eventually("cleaned") { rig.world.finishes == 1 }
      #expect(rig.world.finishes == 1, "\(execution)")
    }
  }

  @Test("cleanup runs once after a failed call")
  func finishOnceWhenFailed() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.execution = .local
    rig.world.duringCall = { rig.world.answer = "" }
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    await Self.eventually("cleaned") { rig.world.finishes == 1 }
    #expect(rig.world.finishes == 1)
  }

  @Test("cleanup runs once when a waiting attempt is deleted, and when preparation is cancelled")
  func finishOnceWhenCancelled() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.execution = .local
    rig.world.localTurn = false
    _ = await Self.schedule(rig, id)
    await Self.eventually("waiting") { rig.lane.summaryWaiting == 1 }
    rig.documents.forget(id)
    await rig.owner.cancelAndWait(id)
    #expect(rig.world.finishes == 1, "a deleted waiting attempt is cleaned up once")

    let other = try Rig()
    let doomed = try other.readyMeeting()
    other.world.holdPrepare = true
    _ = await Self.schedule(other, doomed)
    await Self.eventually("preparing") { other.world.preparing }
    other.documents.forget(doomed)
    try #require(other.owner.activity[doomed] == .waiting)
    let deletion = Task { await other.owner.cancelAndWait(doomed) }
    await Self.eventually("deletion applied cancellation") {
      other.owner.activity[doomed] == nil
    }
    other.world.releasePrepare()
    await deletion.value
    #expect(other.world.finished == [Self.row(.cancelled, .hosted)])
    #expect(
      other.world.finishes == 1, "a preparation that succeeded after the cancel is cleaned up")
  }

  /// #4353 D6: the attempt reads the cloud model list once, with its selection, and a refresh
  /// while it runs neither reaches its preparation nor cancels it.
  @Test("an attempt prepares under the list it started with; a refresh mid-attempt changes nothing")
  func attemptKeepsItsCloudModelList() async throws {
    func list(_ id: String) throws -> CloudModelList {
      try CloudModelList.validated(
        from: Data(
          #"{"schema":2,"updated":"2026-11-04","models":[{"provider":"openAI","id":"\#(id)","recommended":false,"hidden":false,"request":{"openAIEffort":"low","temperature":"omit"},"supportsChatCompletions":true,"allowsFileBatch":true}]}"#
            .utf8)
      ).get()
    }
    let rig = try Rig()
    let id = try rig.readyMeeting()
    let started = try list("gpt-started")
    rig.world.cloudModelList = started
    rig.world.holdPrepare = true
    _ = await Self.schedule(rig, id)
    await Self.eventually("preparing") { rig.world.preparing }
    rig.world.cloudModelList = try list("gpt-refreshed")
    rig.world.releasePrepare()
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.written, .hosted)], "a refresh never cancels")
    #expect(rig.world.preparedLists.map { $0?.revision } == [started.revision])
  }

  @Test("a failed preparation has nothing to clean up")
  func noFinishWithoutPreparation() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.unavailable = .notReady
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finishes == 0)
  }

  @Test("a borrow that must wait gives the lane back, then the summary is written once")
  func borrowRetryThenWrite() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.execution = .local
    rig.world.borrowAnswers = [.retryLater, .ready]
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.written, .local)])
    #expect(rig.world.borrows == 2, "asked again after the wait")
    #expect(rig.world.calls.count == 1, "no call ran without the engine")
    await Self.eventually("cleaned") { rig.world.finishes == 1 }
    await Self.eventually("lane free") { rig.lane.summaryActive == false }
  }

  @Test("the next local attempt waits for the previous attempt's cleanup before it borrows")
  func nextAttemptWaitsForCleanup() async throws {
    let rig = try Rig()
    let first = try rig.readyMeeting()
    let second = try rig.readyMeeting()
    rig.world.execution = .local
    rig.world.borrowAnswers = []
    rig.world.holdFinish = true
    _ = await Self.schedule(rig, first)
    await Self.eventually("first cleanup parked") { rig.world.finishWaiting }
    #expect(rig.world.borrows == 1)
    _ = await Self.schedule(rig, second)
    await Self.eventually("both local attempts queued") {
      rig.lane.summaryWaiting == 2
    }
    #expect(
      rig.world.borrows == 1, "the second attempt does not borrow before the first is cleaned up")
    #expect(rig.world.calls.count == 1)
    rig.world.holdFinish = false
    rig.world.releaseFinish()
    await Self.eventually("both written") { rig.world.finished.count == 2 }
    #expect(rig.world.borrows == 2)
    #expect(rig.world.finishes == 2)
  }

  @Test("a new engine revision makes the saved summary out of date")
  func artifactRevisionMakesItStale() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.artifactRevision = "eg1-1.2-c003"
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.owner.isOutOfDate(id) == false)
    rig.world.artifactRevision = "eg1-1.3-c001"
    #expect(rig.owner.isOutOfDate(id))
  }

  // A size changed while a summary is written must never leave it saved under the wrong size's identity.
  @Test(
    "a summary written under its attempt's revision is saved with it; a revision changed meanwhile saves nothing"
  )
  func theSavedSummaryKeepsItsAttemptRevision() async throws {
    func prepared(_ world: World) {
      world.prepareOverride = {
        .success(
          MeetingSummaryProviders.Prepared(
            execution: world.execution, window: world.window,
            complete: { @MainActor _, prompt in try await world.call(prompt) },
            artifactRevision: "mini|rev"))
      }
    }
    // Control: nothing changes, so the summary is saved under the attempt's revision.
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.artifactRevision = "mini|rev"
    prepared(rig.world)
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.written, .hosted)])
    let inputs = try #require(try rig.manifest(id).summary?.inputs)
    #expect(
      inputs.configurationSHA256
        == MeetingSummary.configurationFingerprint(
          provider: .openAI, model: "gpt-4o-mini", artifactRevision: "mini|rev"))

    // The revision changes while the call is out: the attempt is stale and nothing is saved.
    let other = try Rig()
    let otherID = try other.readyMeeting()
    other.world.artifactRevision = "mini|rev"
    prepared(other.world)
    other.world.holdCalls = true
    _ = await Self.schedule(other, otherID)
    await Self.eventually("calling") { other.world.callsWaiting == 1 }
    other.world.artifactRevision = "full-rev"
    other.world.releaseCall()
    await Self.eventually("finished") { other.world.finished.count == 1 }
    #expect(other.world.finished == [Self.row(.stale, .hosted)])
    #expect(try other.manifest(otherID).summary == nil)
  }

  @Test("deleting a meeting ends its summary: one cancelled row, nothing written")
  func deletion() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.execution = .local
    rig.world.localTurn = false
    _ = await Self.schedule(rig, id)
    await Self.eventually("waiting") { rig.lane.summaryWaiting == 1 }
    rig.documents.forget(id)
    await rig.owner.cancelAndWait(id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.cancelled, .local)])
    #expect(rig.world.calls.isEmpty)
    #expect(rig.summaryOnDisk(id) == nil)
    await Self.eventually("lane free") { rig.lane.summaryActive == false }
  }

  @Test("#4148: known empty input settles as nothing to summarize; unavailable input still cancels")
  func emptyInputOutcome() async throws {
    for noWords in [true, false] {
      let rig = try Rig()
      let id = try rig.readyMeeting()
      rig.world.noWords = noWords
      rig.world.visible = noWords
      #expect(await Self.schedule(rig, id) == .scheduled)
      await Self.eventually("settled") { rig.world.finished.count == 1 }
      #expect(
        rig.world.finished == [Self.row(noWords ? .nothingToSummarize : .cancelled, .hosted)])
      #expect(rig.world.calls.isEmpty)
      #expect(rig.summaryOnDisk(id) == nil)
      #expect(try rig.manifest(id).summaryPending == nil)
      #expect(try rig.manifest(id).summaryMissed == (noWords ? nil : true))
      #expect(rig.owner.activity[id] == nil)
    }
  }

  @Test("#4148: a direct Write on an empty meeting settles; later words are summarized")
  func emptyWriteRequest() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.noWords = true
    #expect(rig.owner.hasNothingToSummarize(id))
    #expect(await rig.owner.requestWrite(id) == .started)
    await Self.eventually("empty settled") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.nothingToSummarize, .hosted)])
    #expect(rig.world.calls.isEmpty)
    rig.world.noWords = false
    #expect(rig.owner.hasNothingToSummarize(id) == false)
    #expect(await rig.owner.requestWrite(id) == .started)
    await Self.eventually("written") { rig.world.finished.count == 2 }
    #expect(rig.world.finished.last == Self.row(.written, .hosted))
    rig.world.noWords = true
    #expect(rig.owner.isOutOfDate(id), "a generated summary whose words are gone is out of date")
    #expect(rig.documents.summary(id) != nil, "and stays visible")
  }

  @Test("a quit leaves the summary owed and sends nothing; the relaunch finishes it once")
  func quitAndRelaunch() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.execution = .local
    rig.world.localTurn = false
    _ = await Self.schedule(rig, id)
    await Self.eventually("waiting") { rig.lane.summaryWaiting == 1 }
    #expect(try rig.manifest(id).summaryPending == true)
    rig.owner.prepareForTermination()
    await Self.eventually("stopped") { rig.lane.summaryActive == false }
    #expect(rig.world.finished.isEmpty, "the attempt is not over")
    #expect(try rig.manifest(id).summaryPending == true)

    // The relaunch: a new owner over fresh documents.
    rig.world.localTurn = true
    let relaunched = rig.makeOwner(documents: Rig.documents(rig.store))
    await relaunched.resumeOwed(readyMeetingIDs: [id])
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.written, .local)])
    #expect(try rig.manifest(id).summaryPending == nil)
    await relaunched.resumeOwed(readyMeetingIDs: [id])
    #expect(relaunched.isWriting(id) == false, "nothing is owed any more")
  }

  @Test("a failed summary logs and emits its failure reason", .tags(.observabilityContract))
  func generationFailureLog() async throws {
    let cases:
      [(
        Error?, MeetingSummaryFinishedTelemetry.FailureReason, MeetingSummaryOwner.Problem
      )] = [
        (
          LLMError.requestFailed("synthetic private response"), .providerFailed,
          .providerFailed
        ),
        (nil, .empty, .providerFailed),
        (TimeoutError(seconds: 180), .timedOut, .providerFailed),
        (
          MeetingSummary.Failure.truncated, .truncated,
          .modelLimit(.init(reason: .truncated, provider: .openAI, attempt: UUID()))
        ),
      ]
    for (error, reason, expectedProblem) in cases {
      let rig = try Rig()
      let id = try rig.readyMeeting()
      rig.world.answer = "  "
      if let error { rig.world.callFailures = [error] }
      _ = await Self.schedule(rig, id)
      await Self.eventually("finished") { rig.world.finished.count == 1 }
      #expect(rig.world.finished == [Self.row(.failed, .hosted, failureReason: reason)])
      if case .modelLimit = expectedProblem {
        guard case .failed(.modelLimit(let limit))? = rig.owner.activity[id],
          limit.reason == .truncated
        else {
          Issue.record("expected truncated modelLimit activity")
          return
        }
      } else {
        #expect(rig.owner.activity[id] == .failed(expectedProblem))
      }
      #expect(try rig.manifest(id).summaryMissed == true, "still known after a relaunch")
      #expect(
        rig.world.logs == [
          "meeting summary finished outcome=failed provider=hosted reason=\(reason.rawValue)"
        ])
    }
  }

  @Test("unreadable notes emit notes_unreadable failure reason", .tags(.observabilityContract))
  func notesUnreadableFailureReason() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    #expect(await rig.documents.load(id))
    rig.documents.setNotes(id, "Follow up")
    try FileManager.default.createDirectory(
      at: rig.store.notesDocumentURL(for: id), withIntermediateDirectories: true)
    _ = await Self.schedule(rig, id)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.failed, .hosted, failureReason: .notesUnreadable)])
    #expect(rig.owner.activity[id] == .failed(.notesUnreadable))
  }

  @Test(
    "manual preview failures and discarded drafts satisfy one-row-per-attempt telemetry",
    .tags(.observabilityContract))
  func previewFailuresEmitTelemetryWithoutCountingUnacceptedDrafts() async throws {
    let choice = HistoryPolishChoice(provider: .claude, model: "claude-test", sendsTextOffMac: true)

    // Failures via startPreview (timedOut, truncated, empty) emit the matching failure reason.
    for (error, reason) in [
      (TimeoutError(seconds: 180) as Error, MeetingSummaryFinishedTelemetry.FailureReason.timedOut),
      (MeetingSummary.Failure.truncated, .truncated),
      (MeetingSummary.Failure.empty, .empty),
    ] {
      let rig = try Rig()
      let id = try rig.readyMeeting()
      rig.world.callFailures = [error]
      rig.owner.startPreview(id, with: choice)
      await Self.eventually("preview failure settled") { rig.world.finished.count == 1 }
      #expect(
        rig.world.finished == [
          Self.row(.failed, .hosted, provider: .claude, failureReason: reason)
        ])
      #expect(
        rig.world.logs == [
          "meeting summary finished outcome=failed provider=hosted reason=\(reason.rawValue)"
        ])
    }

    // Replacing an existing summary holds `.comparing` until Keep new; discarding emits `.cancelled`.
    let replaceRig = try Rig()
    let replaceID = try replaceRig.readyMeeting()
    _ = try replaceRig.store.saveSummary(
      "My own summary.", origin: .userEdited, inputs: nil, meeting: replaceID)
    replaceRig.owner.startPreview(replaceID, with: choice)
    _ = try await replaceRig.preview(replaceID)
    #expect(replaceRig.world.finished.isEmpty, "unaccepted preview draft waits in comparing")
    replaceRig.owner.discardPreview(replaceID)
    #expect(
      replaceRig.world.finished == [Self.row(.cancelled, .hosted, provider: .claude)],
      "discarding a comparing preview records cancelled")

    // Replacing a `.comparing` draft with a new `startPreview`, then keeping the new one.
    replaceRig.owner.startPreview(replaceID, with: choice)
    _ = try await replaceRig.preview(replaceID)
    #expect(replaceRig.world.finished.count == 1)
    replaceRig.owner.startPreview(replaceID, with: choice)
    let kept = try await replaceRig.preview(replaceID)
    #expect(
      replaceRig.world.finished == [
        Self.row(.cancelled, .hosted, provider: .claude),
        Self.row(.cancelled, .hosted, provider: .claude),
      ])
    #expect(await replaceRig.owner.keepPreview(replaceID, candidateID: kept.id))
    #expect(
      replaceRig.world.finished == [
        Self.row(.cancelled, .hosted, provider: .claude),
        Self.row(.cancelled, .hosted, provider: .claude),
        Self.row(.written, .hosted, provider: .claude),
      ])

    // Fresh meeting's first summary auto-keeps and emits `.written` once.
    let firstRig = try Rig()
    let firstID = try firstRig.readyMeeting()
    firstRig.owner.startPreview(firstID, with: choice)
    await Self.eventually("first preview kept") { firstRig.world.finished.count == 1 }
    #expect(firstRig.world.finished == [Self.row(.written, .hosted, provider: .claude)])

    // Cancelling an in-flight preview while generating emits `.cancelled` once.
    let cancelRig = try Rig()
    let cancelID = try cancelRig.readyMeeting()
    cancelRig.world.holdCalls = true
    cancelRig.owner.startPreview(cancelID, with: choice)
    await Self.eventually("preview calling") { cancelRig.world.callsWaiting == 1 }
    cancelRig.owner.discardPreview(cancelID)
    cancelRig.world.holdCalls = false
    cancelRig.world.releaseCall()
    await Self.eventually("cancelled preview stopped") { !cancelRig.owner.isWriting(cancelID) }
    #expect(cancelRig.world.finished == [Self.row(.cancelled, .hosted, provider: .claude)])
  }

  @Test(
    "Highlights recovery preserves underlying EG-M failure reason when saved",
    .tags(.observabilityContract))
  func highlightsRecoveryPreservesFailureReason() async throws {
    for (answer, error, reason) in [
      ("**Title:** Only", nil as Error?, MeetingSummaryFinishedTelemetry.FailureReason.empty),
      ("", TimeoutError(seconds: 180), .timedOut),
      ("", MeetingSummary.Failure.truncated, .truncated),
    ] {
      let rig = try Rig()
      rig.world.provider = .egM
      rig.world.execution = .local
      rig.world.window = MeetingSummary.Window(
        contextTokens: 8_192, outputReserveTokens: 1_500, endReminder: true, recovery: .highlights)
      rig.world.answer = answer
      if let error { rig.world.callFailures = [error] }
      let id = try rig.readyMeeting()
      _ = await Self.schedule(rig, id)
      await Self.eventually("highlights scheduled") { rig.world.finished.count == 1 }
      #expect(
        rig.world.finished == [
          Self.row(.written, .local, provider: .egM, fallback: .highlights, failureReason: reason)
        ])
      #expect(
        rig.world.logs == [
          "meeting summary finished outcome=written provider=local fallback=highlights reason=\(reason.rawValue)"
        ])
      let saved = try #require(rig.summaryOnDisk(id))
      #expect(saved.contains("we ship Friday"))
      #expect(try rig.manifest(id).summary?.writer == .excerpts)
    }

    // Preview replacement path also preserves fallback + failureReason when kept.
    let previewRig = try Rig()
    previewRig.world.provider = .egM
    previewRig.world.execution = .local
    previewRig.world.window = MeetingSummary.Window(
      contextTokens: 8_192, outputReserveTokens: 1_500, endReminder: true, recovery: .highlights)
    previewRig.world.callFailures = [MeetingSummary.Failure.truncated]
    let id = try previewRig.readyMeeting()
    _ = try previewRig.store.saveSummary(
      "Existing summary.", origin: .userEdited, inputs: nil, meeting: id)
    previewRig.owner.startPreview(id, with: HistoryPolishChoice(provider: .egM, model: "eg-m"))
    let candidate = try await previewRig.preview(id)
    #expect(await previewRig.owner.keepPreview(id, candidateID: candidate.id))
    #expect(
      previewRig.world.finished == [
        Self.row(.written, .local, provider: .egM, fallback: .highlights, failureReason: .truncated)
      ])
    #expect(try previewRig.manifest(id).summary?.writer == .excerpts)
  }

  @Test(
    "quitting records cancelled manual previews without double-counting an in-flight keep",
    .tags(.observabilityContract))
  func quitRecordsCancelledManualPreviewWithoutDoubleCountingKeep() async throws {
    let choice = HistoryPolishChoice(provider: .claude, model: "claude-test", sendsTextOffMac: true)

    // In-flight `.generating` preview records one `.cancelled` row synchronously on quit.
    let genRig = try Rig()
    let genID = try genRig.readyMeeting()
    genRig.world.holdCalls = true
    genRig.owner.startPreview(genID, with: choice)
    await Self.eventually("preview calling") { genRig.world.callsWaiting == 1 }
    genRig.owner.prepareForTermination()
    genRig.world.holdCalls = false
    genRig.world.releaseCall()
    await Self.eventually("terminated preview settled") { !genRig.owner.isWriting(genID) }
    #expect(genRig.world.finished == [Self.row(.cancelled, .hosted, provider: .claude)])

    // First-summary auto-keep already inside `keepPreview` emits only `.written` when quit hits.
    let base = try Rig()
    let gate = MeetingDocumentsOwnerTests.DebounceGate()
    defer { gate.open() }
    let keepRig = try Rig(
      sharing: base,
      documents: Rig.documents(base.store, afterGeneratedWrite: { await gate.wait() }))
    let keepID = try keepRig.readyMeeting()
    keepRig.owner.startPreview(keepID, with: choice)
    await Self.eventually("first-summary keep parked") { gate.waiting == 1 }
    keepRig.owner.prepareForTermination()
    #expect(keepRig.world.finished.isEmpty, "in-flight keep waits to settle its own row")
    gate.open()
    await Self.eventually("kept save finished") { keepRig.world.finished.count == 1 }
    #expect(keepRig.world.finished == [Self.row(.written, .hosted, provider: .claude)])

    // Once summary save succeeds, telemetry is emitted BEFORE optional reference publishing waits.
    let refRig = try Rig()
    let refGate = MeetingDocumentsOwnerTests.DebounceGate()
    defer { refGate.open() }
    refRig.world.beforeSaveReferences = { await refGate.wait() }
    let refID = try refRig.readyMeeting()
    refRig.owner.startPreview(refID, with: choice)
    await Self.eventually("parked inside saveReferences") { refGate.waiting == 1 }
    refRig.owner.prepareForTermination()
    #expect(
      refRig.world.finished == [Self.row(.written, .hosted, provider: .claude)],
      "kept summary must be recorded at quit boundary before reference write finishes")
    refGate.open()
    await Self.eventually("reference write drained") {
      !refRig.owner.savingFirst.contains(refID) && !refRig.owner.isWriting(refID)
    }
    #expect(refRig.world.finished == [Self.row(.written, .hosted, provider: .claude)])
  }

  @Test(
    "keeping a preview rechecks inputs after save so concurrent edits record stale",
    .tags(.observabilityContract))
  func keptPreviewRechecksInputsAfterSave() async throws {
    let base = try Rig()
    let gate = MeetingDocumentsOwnerTests.DebounceGate()
    defer { gate.open() }
    let rig = try Rig(
      sharing: base,
      documents: Rig.documents(base.store, afterGeneratedWrite: { await gate.wait() }))
    let id = try rig.readyMeeting()
    _ = try rig.store.saveSummary("Existing.", origin: .userEdited, inputs: nil, meeting: id)
    await rig.documents.load(id)
    let choice = HistoryPolishChoice(provider: .claude, model: "claude-test", sendsTextOffMac: true)
    rig.owner.startPreview(id, with: choice)
    let candidate = try await rig.preview(id)

    let keepTask = Task { await rig.owner.keepPreview(id, candidateID: candidate.id) }
    await Self.eventually("keep parked after write") { gate.waiting == 1 }
    rig.world.speakerNames = ["mic:you": "Priya"]
    gate.open()
    #expect(await keepTask.value == true)
    #expect(rig.summaryOnDisk(id) == candidate.text)
    #expect(rig.world.finished == [Self.row(.stale, .hosted, provider: .claude)])
  }

  @Test(
    "deleting a meeting during Keep new records cancelled once",
    .tags(.observabilityContract))
  func deletingMeetingDuringKeepPreviewRecordsCancelledOnce() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    _ = try rig.store.saveSummary("Existing.", origin: .userEdited, inputs: nil, meeting: id)
    #expect(await rig.documents.load(id))
    let choice = HistoryPolishChoice(provider: .claude, model: "claude-test", sendsTextOffMac: true)
    rig.owner.startPreview(id, with: choice)
    let candidate = try await rig.preview(id)

    let hold = MeetingDocumentsOwnerTests.holdFileQueue()
    var released = false
    defer { if !released { hold.signal() } }
    let keepTask = Task { await rig.owner.keepPreview(id, candidateID: candidate.id) }
    await MeetingCoordinatorTests.eventually("keep save pending", drainFiles: false) {
      rig.documents.hasPendingWork
    }
    rig.documents.forget(id)
    await rig.owner.cancelAndWait(id)
    #expect(rig.world.finished.isEmpty, "in-flight keep owns the single cancellation row")
    released = true
    hold.signal()
    #expect(await keepTask.value == false)
    #expect(rig.world.finished == [Self.row(.cancelled, .hosted, provider: .claude)])

    let preRig = try Rig()
    let preID = try preRig.readyMeeting()
    _ = try preRig.store.saveSummary("Existing.", origin: .userEdited, inputs: nil, meeting: preID)
    #expect(await preRig.documents.load(preID))
    preRig.owner.startPreview(preID, with: choice)
    let preCandidate = try await preRig.preview(preID)
    preRig.documents.forget(preID)
    preRig.world.visible = false
    #expect(await preRig.owner.keepPreview(preID, candidateID: preCandidate.id) == false)
    #expect(preRig.world.finished == [Self.row(.cancelled, .hosted, provider: .claude)])
    await preRig.owner.cancelAndWait(preID)
    #expect(preRig.world.finished == [Self.row(.cancelled, .hosted, provider: .claude)])
  }

  @Test("a provider that cannot write now is reported, and the summary is no longer owed")
  func problems() async throws {
    let cases:
      [(
        MeetingSummaryProviders.Unavailable, MeetingSummaryOwner.Problem,
        MeetingSummaryFinishedTelemetry.Outcome
      )] = [
        (.notReady, .notReady, .unsupported), (.ollamaTooOld, .ollamaTooOld, .unsupported),
        (.notForSummaries, .notForSummaries, .unsupported), (.noProvider, .noProvider, .noProvider),
      ]
    for (unavailable, problem, outcome) in cases {
      let rig = try Rig()
      let id = try rig.readyMeeting()
      rig.world.unavailable = unavailable
      _ = await Self.schedule(rig, id)
      await Self.eventually("finished") { rig.world.finished.count == 1 }
      #expect(
        rig.world.finished == [Self.row(outcome, outcome == .noProvider ? .none : .hosted)],
        "R57: none exactly with noProvider")
      #expect(rig.owner.activity[id] == .failed(problem))
      #expect(try rig.manifest(id).summaryPending == nil)
    }
  }

  // MARK: - With the coordinator

  @Test("meeting.ended carries the decision and the notes snapshot; a scheduled summary is written")
  func coordinatorReady() async throws {
    let harness = try MeetingCoordinatorTests.Harness()
    let rig = try Rig()
    let coordinator = harness.coordinator
    coordinator.summaries = rig.makeOwner(documents: coordinator.documents)
    // The owed mark is durable by the time the meeting is ready and its row is sent, so a quit
    // right then never loses the summary.
    var owedAtEnd: Bool?
    harness.onEnded = { _ in
      let id = coordinator.meetings.first?.id
      owedAtEnd = id.flatMap {
        try? harness.store.loadDocuments(meeting: $0).manifest.summaryPending
      }
    }
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    coordinator.documents.setNotes(meetingID, "Ask Priya")
    await coordinator.stop(reason: .user)
    await MeetingCoordinatorTests.livePassFinished(coordinator, meetingID)
    let ended = try #require(harness.ended.last)
    #expect(ended.summaryPlan == .scheduled)
    #expect(ended.hasNotes)
    #expect(owedAtEnd == true, "owed on disk before the ready row")
    await Self.eventually("written") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.written, .hosted)])
    #expect(rig.world.calls.first?.contains("Ask Priya") == true, "the saved notes reach the call")
  }

  /// #3973 C2 (plan §3 item 6): a summary still being written over the earlier transcript
  /// settles before the replacement commits, and the replacement schedules no new summary: the
  /// existing one (if any) stays, out of date, until Write again.
  @Test(
    "Transcribe again: a running summary settles first, and the replacement writes no new summary")
  func retryKeepsTheNewMark() async throws {
    let harness = try MeetingCoordinatorTests.Harness()
    let rig = try Rig()
    let coordinator = harness.coordinator
    coordinator.summaries = rig.makeOwner(documents: coordinator.documents)
    rig.world.holdCalls = true
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await Self.eventually("old call") { rig.world.callsWaiting == 1 }
    let previous: UUID
    do {
      previous = try #require(coordinator.record(id: meetingID)?.committedTranscriptGeneration)
    } catch {
      rig.world.releaseCall()
      throw error
    }

    await MeetingCoordinatorTests.transcribeAgainOnceOffered(coordinator, meetingID: meetingID)
    await Self.eventually("retry pass running") { coordinator.processing?.meetingID == meetingID }
    // The new transcript waits for the old summary: it is not committed while that call runs.
    // settle: bounded negative window; it cannot prove "never", only expose an early start
    try await Task.sleep(for: .milliseconds(200))
    #expect(coordinator.record(id: meetingID)?.state == .processing)
    #expect(rig.world.finished.isEmpty)

    rig.world.releaseCall()
    await Self.eventually("old settled") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.cancelled, .hosted)])
    await MeetingCoordinatorTests.livePassFinished(coordinator, meetingID, replacing: previous)
    #expect(harness.ended.last?.summaryPlan == .notApplicable)
    #expect(
      try harness.store.loadDocuments(meeting: meetingID).manifest.summaryPending != true,
      "nothing is owed")
    // settle: bounded negative window; it cannot prove "never", only expose an early start
    try await Task.sleep(for: .milliseconds(200))
    #expect(rig.world.callsWaiting == 0)
    #expect(rig.world.finished.count == 1)
  }

  /// #3973 C2 (chunk review 2): a first transcript is committed before its History row is
  /// written. When the row cannot be written, the scheduled summary stays owed (never started
  /// against a missing transcript, never dropped) until a launch publishes the row.
  @Test("an unpublished first transcript keeps its summary owed until a launch publishes it")
  func unpublishedFirstTranscriptKeepsItsSummaryOwed() async throws {
    let harness = try MeetingCoordinatorTests.Harness()
    harness.saveError = CocoaError(.fileWriteOutOfSpace)
    let rig = try Rig()
    let coordinator = harness.coordinator
    coordinator.summaries = rig.makeOwner(documents: coordinator.documents)
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await MeetingCoordinatorTests.livePassFinished(coordinator, meetingID)
    #expect(rig.world.finished.isEmpty, "no summary without a published row")
    #expect(try harness.store.loadDocuments(meeting: meetingID).manifest.summaryPending == true)

    // A launch that still cannot publish leaves it owed.
    let stuck = try MeetingCoordinatorTests.Harness(copying: harness.root)
    stuck.saveError = CocoaError(.fileWriteOutOfSpace)
    let stuckRig = try Rig()
    stuck.coordinator.summaries = stuckRig.makeOwner(documents: stuck.coordinator.documents)
    stuck.coordinator.launch()
    // #4218: the receipt is pending from reconciliation, before launch tries to publish; wait
    // for the publication attempt itself (recorded before it fails).
    await Self.eventually("publication tried") {
      stuck.coordinator.isCommitReceiptPending(meetingID) && stuck.saveRequests.count == 1
    }
    // settle: bounded negative window; it cannot prove "never", only expose an early start
    try await Task.sleep(for: .milliseconds(300))
    #expect(stuckRig.world.finished.isEmpty)
    #expect(stuckRig.world.callsWaiting == 0)
    #expect(try stuck.store.loadDocuments(meeting: meetingID).manifest.summaryPending == true)

    // A launch that publishes the row then resumes the owed summary.
    let healed = try MeetingCoordinatorTests.Harness(copying: stuck.root)
    let healedRig = try Rig()
    healed.coordinator.summaries = healedRig.makeOwner(documents: healed.coordinator.documents)
    healed.coordinator.launch()
    await Self.eventually("published") { healed.saved.count == 1 }
    await Self.eventually("written") { healedRig.world.finished.count == 1 }
    #expect(healedRig.world.finished == [Self.row(.written, .hosted)])
  }

  @Test("Transcribe again on a meeting whose local summary waits behind another never deadlocks")
  func retryBehindAWaitingLocalSummary() async throws {
    let harness = try MeetingCoordinatorTests.Harness()
    let rig = try Rig()
    let coordinator = harness.coordinator
    coordinator.summaries = rig.makeOwner(documents: coordinator.documents)
    rig.world.execution = .local
    // As production: a local call waits for dictation and for any final-pass work (R50).
    rig.world.localTurn = false
    rig.world.localTurnCheck = { [world = rig.world] in
      world.localTurn && !coordinator.hasFinalPassWork
    }
    await coordinator.start(from: .history)
    let first = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await MeetingCoordinatorTests.livePassFinished(coordinator, first)
    await coordinator.start(from: .history)
    let second = try #require(coordinator.meetings.first(where: { $0.id != first })?.id)
    await coordinator.stop(reason: .user)
    await MeetingCoordinatorTests.livePassFinished(coordinator, second)
    await Self.eventually("both waiting") { rig.lane.summaryWaiting == 2 }

    // Transcribe again on the second: its waiting summary is cancelled and settles at once,
    // so the final pass is not held behind the first meeting's summary.
    let previous = try #require(coordinator.record(id: second)?.committedTranscriptGeneration)
    await MeetingCoordinatorTests.transcribeAgainOnceOffered(coordinator, meetingID: second)
    await MeetingCoordinatorTests.livePassFinished(coordinator, second, replacing: previous)
    // The cancelled summary's row is sent once its task has ended, which may follow the pass.
    await Self.eventually("waiting summary cancelled") {
      rig.world.finished.contains(Self.row(.cancelled, .local))
    }

    // Dictation ends: the summaries run one local call at a time.
    var concurrent = 0
    var most = 0
    rig.world.duringCall = { [lane = rig.lane] in
      concurrent = lane.summaryCallRunning ? 1 : 0
      most = max(most, concurrent)
    }
    rig.world.localTurn = true
    // #3973 C2: the replacement schedules no new summary; the first meeting's is written.
    await Self.eventually("summary written") {
      rig.world.finished.filter { $0 == Self.row(.written, .local) }.count == 1
    }
    #expect(most == 1, "each call held the lane alone")
    // settle: bounded negative window; it cannot prove "never", only expose an early start
    try await Task.sleep(for: .milliseconds(200))
    #expect(rig.world.finished.count == 2, "one cancelled and one written, nothing else")
  }

  @Test("with the setting off, meeting.ended says off and nothing is written")
  func coordinatorOff() async throws {
    let harness = try MeetingCoordinatorTests.Harness()
    let rig = try Rig()
    rig.world.enabled = false
    let coordinator = harness.coordinator
    coordinator.summaries = rig.makeOwner(documents: coordinator.documents)
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await MeetingCoordinatorTests.livePassFinished(coordinator, meetingID)
    #expect(harness.ended.last?.summaryPlan == .off)
    #expect(harness.ended.last?.hasNotes == false)
    #expect(rig.world.finished.isEmpty)
  }

  @Test("deleting a meeting from the coordinator ends its waiting summary")
  func coordinatorDelete() async throws {
    let harness = try MeetingCoordinatorTests.Harness()
    let rig = try Rig()
    rig.world.execution = .local
    rig.world.localTurn = false
    let coordinator = harness.coordinator
    coordinator.summaries = rig.makeOwner(documents: coordinator.documents)
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    await coordinator.stop(reason: .user)
    await Self.eventually("waiting") { rig.lane.summaryWaiting == 1 }
    await coordinator.delete(meetingID: meetingID)
    await Self.eventually("cancelled") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.cancelled, .local)])
    #expect(rig.world.calls.isEmpty)
  }

  // MARK: - Drains, settling and fences (Codex C13a r1)

  /// Makes every `documents.json` write fail: the file is a directory, so the atomic replace
  /// throws. Returns the undo.
  static func breakManifest(_ rig: Rig, _ id: UUID) throws -> () throws -> Void {
    let url = rig.store.documentsURL(for: id)
    let saved = try? Data(contentsOf: url)
    try? FileManager.default.removeItem(at: url)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    return {
      try FileManager.default.removeItem(at: url)
      if let saved { try saved.write(to: url) }
    }
  }

  @Test("a call in flight holds a relaunch; a deletion returns only once the call has ended")
  func drains() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.holdCalls = true
    _ = await Self.schedule(rig, id)
    await Self.eventually("calling") { rig.world.callsWaiting == 1 }
    #expect(rig.owner.hasWorkInFlight, "a relaunch waits for a hosted call")
    rig.documents.forget(id)
    let deletion = Task { await rig.owner.cancelAndWait(id) }
    // The held call ignores cancellation, as a slow provider may: the deletion waits for it.
    await Task.yield()
    #expect(rig.owner.isWriting(id), "still draining")
    rig.world.releaseCall()
    await deletion.value
    #expect(rig.owner.isWriting(id) == false)
    #expect(rig.owner.hasWorkInFlight == false)
    #expect(rig.summaryOnDisk(id) == nil, "nothing is saved for a deleted meeting")
    #expect(rig.world.finished == [Self.row(.cancelled, .hosted)])
  }

  @Test("a local summary waiting for its turn does not hold a relaunch")
  func waitingDoesNotHoldRelaunch() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.execution = .local
    rig.world.localTurn = false
    _ = await Self.schedule(rig, id)
    await Self.eventually("waiting") { rig.lane.summaryWaiting == 1 }
    #expect(rig.owner.hasWorkInFlight == false, "it is owed on disk and resumes")
    rig.owner.prepareForTermination()
  }

  @Test(
    "#5027: timed-out Apple call settles logical attempt while holding physical lane until call exits"
  )
  func abandonedAppleTimeoutHoldsPhysicalLaneUntilCallExits() async throws {
    let rig = try Rig()
    let deadline1 = AsyncStream<Void>.makeStream()
    let deadline2 = AsyncStream<Void>.makeStream()
    let deadlineIndex = OSAllocatedUnfairLock(initialState: 0)
    defer {
      deadline1.continuation.finish()
      deadline2.continuation.finish()
      rig.world.releaseCall()
      rig.world.releaseCall()
    }
    rig.owner = rig.makeOwner(waitForDeadline: {
      let n = deadlineIndex.withLock {
        $0 += 1
        return $0
      }
      let stream = (n == 1 ? deadline1 : deadline2).stream
      for await _ in stream {}
    })
    let id1 = try rig.readyMeeting()
    let id2 = try rig.readyMeeting()
    rig.world.provider = .appleIntelligence
    rig.world.execution = .local
    rig.world.window = MeetingSummaryProviders.prepareApple(contextTokens: 4_096).window
    rig.world.holdCalls = true

    _ = await Self.schedule(rig, id1)
    await Self.eventually("attempt 1 in physical call") { rig.world.callsWaiting == 1 }
    // Fire attempt 1's deadline only after attempt 1 is confirmed inside the physical call.
    deadline1.continuation.finish()
    await Self.eventually("attempt 1 timed out") { rig.world.finished.count == 1 }
    #expect(
      rig.world.finished == [
        Self.row(.failed, .local, provider: .appleIntelligence, failureReason: .timedOut)
      ])
    #expect(rig.owner.isWriting(id1) == false)
    #expect(rig.lane.summaryCallRunning, "physical Apple call still holds lane")
    #expect(rig.owner.runningLocalSummaryProvider == .appleIntelligence)

    // Attempt 2 queues in `.waiting` without running concurrently while physical call 1 runs.
    _ = await Self.schedule(rig, id2)
    await Self.eventually("attempt 2 waiting on physical lane") { rig.owner.waitsForLocalTurn(id2) }
    #expect(rig.world.callsWaiting == 1, "attempt 2 must wait until physical call 1 exits")

    // Physical call 1 exits -> lane clears -> attempt 2 starts automatically.
    rig.world.releaseCall()
    await Self.eventually("attempt 2 entered call") {
      rig.owner.activity[id2] == .writing && rig.world.callsWaiting == 1
    }
    rig.world.releaseCall()
    await Self.eventually("attempt 2 finished") { rig.world.finished.count == 2 }
    #expect(rig.lane.summaryCallRunning == false)
    #expect(rig.owner.runningLocalSummaryProvider == nil)
  }

  @Test("a quit right after the start sends nothing and leaves the summary owed")
  func quitBeforeTheTaskRuns() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    await rig.documents.setSummaryPending(id, true)
    rig.owner.startOwed(id)
    rig.owner.prepareForTermination()
    await Self.eventually("stopped") { !rig.owner.isWriting(id) }
    #expect(rig.world.finished.isEmpty)
    #expect(try rig.manifest(id).summaryPending == true)
  }

  @Test(
    "a mark that cannot be cleared leaves the attempt owed and silent; a relaunch settles it once")
  func unsettledAttempt() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.unavailable = .notReady
    _ = await Self.schedule(rig, id)
    let undo = try Self.breakManifest(rig, id)
    await Self.eventually("failed") { rig.owner.activity[id] == .failed(.storageFailed) }
    #expect(rig.world.finished.isEmpty, "not settled, so no row yet")

    try undo()
    #expect(try rig.manifest(id).summaryPending == true)
    let relaunched = rig.makeOwner(documents: Rig.documents(rig.store))
    await relaunched.resumeOwed(readyMeetingIDs: [id])
    await Self.eventually("settled") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.unsupported, .hosted)])
    #expect(try rig.manifest(id).summaryPending == nil)
  }

  @Test("Write again with no mark written ends at once with one failed row")
  func writeAgainWithoutMark() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    let undo = try Self.breakManifest(rig, id)
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(
      rig.world.finished == [Self.row(.failed, .hosted, failureReason: .storageFailed)],
      "R57: a hosted kind, never none")
    #expect(rig.world.calls.isEmpty)
    try undo()
  }

  @Test("an edit made after confirming Write again is kept")
  func editAfterConfirmationKept() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    _ = try rig.store.saveSummary("My own words", origin: .userEdited, inputs: nil, meeting: id)
    rig.world.holdCalls = true
    rig.owner.writeAgain(id, replacing: MeetingDocumentHash.sha256("My own words"))
    await Self.eventually("calling") { rig.world.callsWaiting == 1 }
    _ = try rig.store.saveSummary("Newer words", origin: .userEdited, inputs: nil, meeting: id)
    rig.world.releaseCall()
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.stale, .hosted)])
    #expect(rig.summaryOnDisk(id) == "Newer words")
  }

  @Test(
    "a rename while the save is parked after its check: saved with the old names, counted stale")
  func changeDuringSave() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    var release: DispatchSemaphore?
    // The file queue is held from inside the call, so the save the owner queues after its
    // pre-save check is parked behind it.
    rig.world.duringCall = { release = MeetingDocumentsOwnerTests.holdFileQueue() }
    _ = await Self.schedule(rig, id)
    // The call has happened (the queue is held), and the save it queued is waiting behind it.
    // The plain wait: `eventually` also drains the file queue, which the hold blocks.
    await MeetingWorkAdmission.waitUntil {
      rig.world.calls.count == 1 && rig.documents.hasPendingWork
    }
    rig.world.speakerNames = ["mic:you": "Priya"]
    try #require(release).signal()
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.stale, .hosted)], "the post-save check saw the rename")
    #expect(rig.summaryOnDisk(id) == "## Overview\nShip Friday.", "the save itself went through")
    let inputs = try #require(try rig.manifest(id).summary?.inputs)
    #expect(
      inputs.speakerNamesSHA256 == MeetingSummaryOwner.speakerNamesSHA256(["mic:you": "You"]),
      "it records the names it was written from, so it shows out of date")
  }

  @Test("a mark that cannot be written at ready still ends with exactly one row")
  func markWriteFailsAtReady() async throws {
    let harness = try MeetingCoordinatorTests.Harness()
    let rig = try Rig()
    let coordinator = harness.coordinator
    let owner = rig.makeOwner(documents: coordinator.documents)
    coordinator.summaries = owner
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    let url = harness.store.documentsURL(for: meetingID)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    // Settled in the same turn as the ready row: read at that moment.
    var rowsAtEnd: [MeetingSummaryFinishedTelemetry]?
    harness.onEnded = { _ in rowsAtEnd = rig.world.finished }
    await coordinator.stop(reason: .user)
    // #4198: the mark settles after the History publication that follows `.ready`.
    await MeetingCoordinatorTests.livePassFinished(coordinator, meetingID)
    #expect(harness.ended.last?.summaryPlan == .scheduled)
    #expect(rowsAtEnd == [], "nothing settled before the ready row")
    #expect(
      rig.world.finished == [Self.row(.failed, .hosted, failureReason: .storageFailed)],
      "settled at once, no attempt to lose")
    #expect(owner.isWriting(meetingID) == false, "no attempt was started")
    #expect(owner.activity[meetingID] == .failed(.storageFailed))
    #expect(rig.world.calls.isEmpty, "nothing is written without its mark")
    try FileManager.default.removeItem(at: url)
  }

  @Test("a replaced attempt never ends the new one, and a deletion waits for both")
  func replacedAttempts() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.holdCalls = true
    _ = await Self.schedule(rig, id)
    await Self.eventually("A calling") { rig.world.callsWaiting == 1 }
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("B calling") { rig.world.callsWaiting == 2 }
    // A's call ignores cancellation and ends first; B stays the current attempt.
    rig.world.releaseCall()
    await Self.eventually("A settled") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.cancelled, .hosted)])
    #expect(rig.owner.isWriting(id), "B is still the meeting's attempt")

    // A third attempt C replaces B while B still runs; deleting waits for both B and C.
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("C calling") { rig.world.callsWaiting == 2 }
    rig.documents.forget(id)
    let deletion = Task { await rig.owner.cancelAndWait(id) }
    rig.world.releaseCall()
    await Task.yield()
    #expect(rig.world.finished.count < 3, "the deletion is still draining C")
    rig.world.releaseCall()
    await deletion.value
    #expect(rig.world.finished.count == 3)
    #expect(rig.summaryOnDisk(id) == nil)
  }

  @Test("a quit during preparation keeps the summary owed and silent; a deletion is a cancel")
  func cancelledDuringPreparation() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.holdPrepare = true
    rig.world.unavailable = .notReady
    _ = await Self.schedule(rig, id)
    await Self.eventually("preparing") { rig.world.preparing }
    rig.owner.prepareForTermination()
    rig.world.releasePrepare()
    await Self.eventually("stopped") { !rig.owner.isWriting(id) }
    #expect(rig.world.finished.isEmpty)
    #expect(try rig.manifest(id).summaryPending == true)

    let other = try Rig()
    let doomed = try other.readyMeeting()
    other.world.holdPrepare = true
    other.world.unavailable = .notReady
    _ = await Self.schedule(other, doomed)
    await Self.eventually("preparing") { other.world.preparing }
    other.documents.forget(doomed)
    let deletion = Task { await other.owner.cancelAndWait(doomed) }
    await Task.yield()
    other.world.releasePrepare()
    await deletion.value
    #expect(other.world.finished == [Self.row(.cancelled, .hosted)])
  }

  @Test("a summary paused for its turn between two calls does not hold a relaunch")
  func pausedBetweenCalls() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.execution = .local
    rig.world.window = MeetingSummary.Window(contextTokens: 4_096, outputReserveTokens: 1_500)
    rig.world.transcript = Array(
      repeating: "Speaker 1: " + String(repeating: "word ", count: 60), count: 120
    )
    .joined(separator: "\n")
    // After the first call, dictation takes the turn.
    rig.world.duringCall = { rig.world.localTurn = false }
    _ = await Self.schedule(rig, id)
    await Self.eventually("paused") {
      rig.world.calls.count == 1 && rig.owner.activity[id] == .waiting
    }
    #expect(rig.owner.hasWorkInFlight == false, "owed on disk; a relaunch may go ahead")
    #expect(rig.lane.summaryCallRunning == false)
    rig.world.duringCall = nil
    rig.world.localTurn = true
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.written, .local)])
  }

  @Test("deleting a recording with notes reports has_notes")
  func deletionKeepsNotesFact() async throws {
    let harness = try MeetingCoordinatorTests.Harness()
    let rig = try Rig()
    let coordinator = harness.coordinator
    coordinator.summaries = rig.makeOwner(documents: coordinator.documents)
    await coordinator.start(from: .history)
    let meetingID = try #require(coordinator.meetings.first?.id)
    coordinator.documents.setNotes(meetingID, "Ask Priya")
    await coordinator.delete(meetingID: meetingID)
    let ended = try #require(harness.ended.last)
    #expect(ended.outcome == .deletedBeforeReady)
    #expect(ended.hasNotes)
  }

  @Test("a queued meeting the queue cannot run never holds summaries back")
  func unrunnableQueueDoesNotBlock() async throws {
    let harness = try MeetingCoordinatorTests.Harness()
    let rig = try Rig()
    rig.world.execution = .local
    var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try harness.store.create(record)
    record.state = .queued
    try harness.store.save(record)
    var ready = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
    try harness.store.create(ready)
    ready.state = .ready
    try harness.store.save(ready)
    _ = try harness.store.setSummaryPending(true, meeting: ready.id)
    // Too little disk: the queue stops and leaves the meeting queued.
    harness.freeBytes = 10_000_000
    let coordinator = harness.coordinator
    rig.world.localTurnCheck = { !coordinator.hasFinalPassWork }
    coordinator.summaries = rig.makeOwner(documents: coordinator.documents)
    coordinator.launch()
    await Self.eventually("listed") { coordinator.record(id: record.id) != nil }
    await Self.eventually("queue stopped") {
      coordinator.queueWaitsForSpace && !coordinator.hasFinalPassWork
    }
    await Self.eventually("summary written") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.written, .local)])
    #expect(coordinator.record(id: record.id)?.state == .queued)
  }

  @Test("an attempt replaced while its failing clear waits still settles once; nothing stays owed")
  func replacedDuringFailedClear() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.unavailable = .notReady
    // A ends at once (not ready); its clear is parked behind a held file queue, held right
    // after A starts and before its task runs.
    await rig.documents.setSummaryPending(id, true)
    rig.owner.startOwed(id)
    let hold = MeetingDocumentsOwnerTests.holdFileQueue()
    await MeetingWorkAdmission.waitUntil { rig.documents.hasPendingWork }
    // A's clear will fail; the manifest is restored right after it, before B's own writes.
    let undo = try Self.breakManifest(rig, id)
    MeetingFileWriter.queue.async { try? undo() }
    rig.owner.writeAgain(id, replacing: nil)
    hold.signal()
    await Self.eventually("both settled") { rig.world.finished.count == 2 }
    #expect(
      rig.world.finished == [Self.row(.unsupported, .hosted), Self.row(.unsupported, .hosted)])
    #expect(try rig.manifest(id).summaryPending == nil, "no owed work is left")
    #expect(rig.owner.isWriting(id) == false)
  }

  // MARK: - The Summary tab's owners (C13b)

  @Test(
    "an edit makes the summary the user's own, keeps its inputs, and holds a relaunch until saved")
  func summaryEdit() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    _ = await Self.schedule(rig, id)
    await Self.eventually("written") { rig.world.finished.count == 1 }
    #expect(await rig.documents.load(id))
    let generatedInputs = try rig.manifest(id).summary?.inputs
    rig.documents.setSummary(id, "## Overview\nShip Friday. Priya owns it.")
    #expect(rig.documents.hasPendingWork, "an unsaved edit holds a relaunch")
    #expect(await rig.documents.flushSummary(id))
    #expect(rig.summaryOnDisk(id) == "## Overview\nShip Friday. Priya owns it.")
    let manifest = try rig.manifest(id)
    #expect(manifest.summary?.origin == .userEdited)
    #expect(
      manifest.summary?.inputs == generatedInputs, "still shows out of date if the meeting changes")
  }

  @Test("a generated summary that arrives while the user types keeps the typing")
  func generatedDuringTyping() async throws {
    let base = try Rig()
    // The edit's own debounced save never runs here: only the owner can save the typing.
    let gate = MeetingDocumentsOwnerTests.DebounceGate()
    defer { gate.open() }
    let documents = Rig.documents(base.store, debounce: { await gate.wait() })
    let rig = try Rig(sharing: base, documents: documents)
    let id = try rig.readyMeeting()
    _ = await Self.schedule(rig, id)
    await Self.eventually("first") { rig.world.finished.count == 1 }
    #expect(await rig.documents.load(id))
    rig.world.holdCalls = true
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("calling") { rig.world.callsWaiting == 1 }
    // Typed, not yet saved (the debounce has not run), when the answer arrives.
    rig.documents.setSummary(id, "My own words")
    rig.world.releaseCall()
    await Self.eventually("second") { rig.world.finished.count == 2 }
    #expect(rig.world.finished.last == Self.row(.stale, .hosted))
    #expect(rig.summaryOnDisk(id) == "My own words")
    #expect(rig.documents.summary(id) == "My own words")
  }

  @Test("out of date exactly when the recorded inputs differ; a summary with no inputs never is")
  func outOfDate() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    #expect(rig.owner.isOutOfDate(id) == false, "no summary")
    _ = await Self.schedule(rig, id)
    await Self.eventually("written") { rig.world.finished.count == 1 }
    #expect(await rig.documents.load(id))
    #expect(rig.owner.isOutOfDate(id) == false)
    rig.world.speakerNames = ["mic:you": "Priya"]
    #expect(rig.owner.isOutOfDate(id), "a rename")
    rig.world.speakerNames = ["mic:you": "You"]
    rig.world.model = "gpt-4.1"
    #expect(rig.owner.isOutOfDate(id), "another model")

    let other = try Rig()
    let written = try other.readyMeeting()
    _ = try other.store.saveSummary("Mine", origin: .userEdited, inputs: nil, meeting: written)
    #expect(await other.documents.load(written))
    other.world.speakerNames = ["mic:you": "Priya"]
    #expect(other.owner.isOutOfDate(written) == false, "the user's own summary records no inputs")
  }

  /// #3973 C2 (plan §3 item 6): a Transcribe again commits a new transcript generation, so a
  /// generated summary is out of date even when the new words are byte for byte the same.
  @Test("a new transcript attempt makes a generated summary out of date, even with identical words")
  func newAttemptMakesTheSummaryOutOfDate() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.transcriptAttemptID = UUID()
    _ = await Self.schedule(rig, id)
    await Self.eventually("written") { rig.world.finished.count == 1 }
    #expect(await rig.documents.load(id))
    #expect(rig.owner.isOutOfDate(id) == false, "control: the same attempt is current")
    rig.world.transcriptAttemptID = UUID()
    #expect(rig.owner.isOutOfDate(id), "same words, a new attempt")
  }

  @Test("a final pass's wait names its real reason: dictation, or a meeting summary on this Mac")
  func waitReasons() {
    var processing = MeetingCoordinator.Processing(meetingID: UUID(), stage: nil)
    processing.waitingForDictation = true
    #expect(
      MeetingsPresentation.stage(processing, waitingOnSummary: false) == "Paused while you dictate")
    #expect(
      MeetingsPresentation.stage(processing, waitingOnSummary: true)
        == "Paused while a meeting summary is written")
  }

  @Test("every summary problem has its own message, and the engine ones open Summaries settings")
  func problemCopy() {
    let problems: [MeetingSummaryOwner.Problem] = [
      .noProvider, .notForSummaries, .notReady, .ollamaTooOld,
      .modelLimit(.init(reason: .tooLong, provider: .egOne, attempt: UUID())),
      .providerFailed, .notesUnreadable, .storageFailed,
    ]
    let messages = problems.map(MeetingSummaryView.message)
    #expect(Set(messages).count == problems.count)
    #expect(messages.allSatisfy { !$0.isEmpty })
    #expect(
      problems.filter(MeetingSummaryView.opensSummarySettings)
        == [.noProvider, .notForSummaries, .notReady, .ollamaTooOld])
  }

  @Test("model limits keep the attempted engine and preserve existing outcomes")
  func modelLimits() async throws {
    let cases:
      [(
        MeetingSummary.Failure, MeetingSummaryOwner.LimitFailure.Reason?,
        MeetingSummaryFinishedTelemetry.Outcome
      )] = [
        (.tooLong, .tooLong, .unsupported),
        (.truncated, .truncated, .failed),
        (.providerFailed, nil, .failed),
      ]
    for (failure, expectedReason, outcome) in cases {
      let rig = try Rig()
      let (id, saved) = try await Self.writtenMeeting(rig)
      rig.world.holdCalls = true
      rig.world.callFailures = [failure]
      rig.owner.writeAgain(id, replacing: nil)
      await Self.eventually("call held") { rig.world.callsWaiting == 1 }
      rig.world.provider = .claude
      rig.world.model = "claude-new"
      rig.world.releaseCall()
      await Self.eventually("settled failure") { rig.world.finished.count == 1 }
      let reason: MeetingSummaryFinishedTelemetry.FailureReason? =
        failure == .truncated ? .truncated : (failure == .providerFailed ? .providerFailed : nil)
      #expect(rig.world.finished == [Self.row(outcome, .hosted, failureReason: reason)])
      #expect(rig.summaryOnDisk(id) == saved)
      if let expectedReason {
        let limit = try #require(rig.world.shownLimits.first)
        #expect(rig.world.shownLimits == [limit])
        #expect(limit.reason == expectedReason)
        #expect(limit.provider == .openAI)
        #expect(rig.owner.activity[id] == .failed(.modelLimit(limit)))
        #expect(rig.world.limitIsCurrent?() == true)
        await rig.owner.settleBeforeNewTranscript(id)
        #expect(rig.world.limitIsCurrent?() == false)
      } else {
        #expect(rig.world.shownLimits.isEmpty)
        #expect(rig.owner.activity[id] == .failed(.providerFailed))
      }
    }
  }

  @Test("replacing the transcript during limit cleanup does not publish the old failure")
  func transcriptReplacementSuppressesLimit() async throws {
    let rig = try Rig()
    let (id, saved) = try await Self.writtenMeeting(rig)
    rig.world.callFailures = [MeetingSummary.Failure.truncated]
    rig.world.holdFinish = true
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("attempt entered cleanup") { rig.world.finishWaiting }
    // Replacement cancels the attempt before suspending to drain it.
    Task { rig.world.releaseFinish() }
    await rig.owner.settleBeforeNewTranscript(id)
    #expect(rig.world.finished == [Self.row(.failed, .hosted, failureReason: .truncated)])
    #expect(rig.world.shownLimits.isEmpty)
    #expect(rig.owner.activity[id] == nil)
    #expect(rig.summaryOnDisk(id) == saved)
  }

  @Test("closing History keeps the settled model limit until the user dismisses it")
  func previewLimitSurvivesClosingHistory() async throws {
    let rig = try Rig()
    let (id, saved) = try await Self.writtenMeeting(rig)
    rig.world.callFailures = [MeetingSummary.Failure.truncated]
    rig.owner.startPreview(id, with: HistoryPolishChoice(provider: .claude, model: "claude-test"))
    await Self.eventually("limit settled") { rig.world.shownLimits.count == 1 }
    let failure = try #require(rig.world.shownLimits.first)
    rig.owner.closePreview(id)
    guard case .modelLimit(let retained)? = rig.owner.previews[id] else {
      Issue.record("the actionable failure disappeared on closing History")
      return
    }
    #expect(retained == failure)
    #expect(retained.provider == .claude)
    #expect(rig.summaryOnDisk(id) == saved)
    rig.owner.discardPreview(id)
    #expect(rig.owner.previews[id] == nil)
    #expect(rig.world.limitIsCurrent?() == false)
  }

  // MARK: - Summary tab review fixes (Codex C13b-1 r1)

  @Test("typing during a held generated save stays on screen and ends on disk as the user's")
  func typingDuringGeneratedSave() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    _ = await Self.schedule(rig, id)
    await Self.eventually("first") { rig.world.finished.count == 1 }
    #expect(await rig.documents.load(id))
    var release: DispatchSemaphore?
    rig.world.duringCall = { release = MeetingDocumentsOwnerTests.holdFileQueue() }
    rig.owner.writeAgain(id, replacing: nil)
    await MeetingWorkAdmission.waitUntil {
      rig.world.calls.count == 2 && rig.documents.hasPendingWork
    }
    // The generated save is parked; the user types now.
    rig.documents.setSummary(id, "Typed while it saved")
    try #require(release).signal()
    await Self.eventually("second") { rig.world.finished.count == 2 }
    #expect(rig.documents.summary(id) == "Typed while it saved", "the typing stays on screen")
    #expect(await rig.documents.flushSummary(id))
    #expect(rig.summaryOnDisk(id) == "Typed while it saved")
    #expect(try rig.manifest(id).summary?.origin == .userEdited)
  }

  @Test("unsaved notes and unreadable meeting facts both show a summary as out of date")
  func outOfDateWhileUnsure() async throws {
    let base = try Rig()
    let gate = MeetingDocumentsOwnerTests.DebounceGate()
    defer { gate.open() }
    let rig = try Rig(
      sharing: base, documents: Rig.documents(base.store, debounce: { await gate.wait() }))
    let id = try rig.readyMeeting()
    _ = await Self.schedule(rig, id)
    await Self.eventually("written") { rig.world.finished.count == 1 }
    #expect(await rig.documents.load(id))
    #expect(rig.owner.isOutOfDate(id) == false)
    rig.documents.setNotes(id, "A new note")
    #expect(rig.owner.isOutOfDate(id), "notes typed and not yet saved")
    gate.open()
    #expect(await rig.documents.flush(id))
    #expect(rig.owner.isOutOfDate(id), "saved notes: a newer revision")

    let other = try Rig()
    let meeting = try other.readyMeeting()
    _ = await Self.schedule(other, meeting)
    await Self.eventually("written") { other.world.finished.count == 1 }
    #expect(await other.documents.load(meeting))
    other.world.visible = false
    #expect(other.owner.isOutOfDate(meeting), "facts that cannot be read are never current")
  }

  @Test("two presses during a held save start one attempt; a failed save starts none")
  func writeRequests() async throws {
    let base = try Rig()
    // The edit's own debounced save is held, so only the press's flush saves it.
    let gate = MeetingDocumentsOwnerTests.DebounceGate()
    defer { gate.open() }
    let rig = try Rig(
      sharing: base, documents: Rig.documents(base.store, debounce: { await gate.wait() }))
    let id = try rig.readyMeeting()
    _ = await Self.schedule(rig, id)
    await Self.eventually("first") { rig.world.finished.count == 1 }
    #expect(await rig.documents.load(id))
    rig.documents.setSummary(id, "Edited")
    let hold = MeetingDocumentsOwnerTests.holdFileQueue()
    let first = Task { await rig.owner.requestWrite(id) }
    await MeetingWorkAdmission.waitUntil { rig.owner.requesting.contains(id) }
    #expect(await rig.owner.requestWrite(id) == .refused, "a second press does nothing")
    hold.signal()
    let answer = await first.value
    #expect(answer == .needsConfirmation(MeetingDocumentHash.sha256("Edited")))
    #expect(rig.world.calls.count == 1, "nothing starts before the confirmation")

    let broken = try Rig()
    let meeting = try broken.readyMeeting()
    #expect(await broken.documents.load(meeting))
    // A summary must exist to be edited; then every save of it fails (documents.json).
    _ = try broken.store.saveSummary("Generated", origin: .generated, inputs: nil, meeting: meeting)
    _ = await broken.documents.load(meeting)
    let freshDocuments = Rig.documents(broken.store)
    let brokenRig = try Rig(sharing: broken, documents: freshDocuments)
    #expect(await freshDocuments.load(meeting))
    let undo = try Self.breakManifest(brokenRig, meeting)
    defer { try? undo() }
    freshDocuments.setSummary(meeting, "Mine")
    _ = await freshDocuments.flushSummary(meeting)
    #expect(await brokenRig.owner.requestWrite(meeting) == .refused)
    #expect(brokenRig.owner.activity[meeting] == .failed(.storageFailed))
    #expect(brokenRig.world.calls.isEmpty)
    #expect(freshDocuments.summary(meeting) == "Mine", "the typing is kept")
  }

  @Test("the Summary tab's guidance follows the current setting, whatever any attempt did")
  func configurationGuidance() throws {
    let rig = try Rig()
    rig.world.provider = .none
    #expect(rig.owner.configurationProblem() == .noProvider)
    rig.world.provider = .egM
    #expect(rig.owner.configurationProblem() == nil)
    rig.world.provider = .egOne
    #expect(rig.owner.configurationProblem() == .notForSummaries)
    rig.world.provider = .s1Mini
    #expect(rig.owner.configurationProblem() == .notForSummaries)
    rig.world.provider = .ollama
    rig.world.model = "eg-1:q4"
    #expect(rig.owner.configurationProblem() == .notForSummaries)
    rig.world.provider = .openAI
    rig.world.model = "gpt-4o-mini"
    #expect(rig.owner.configurationProblem() == nil)
  }

  @Test("an older result held while newer typing is fully saved never replaces it")
  func olderResultAfterSavedEdit() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    _ = await Self.schedule(rig, id)
    await Self.eventually("first") { rig.world.finished.count == 1 }
    #expect(await rig.documents.load(id))
    rig.world.holdCalls = true
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("held") { rig.world.callsWaiting == 1 }
    rig.documents.setSummary(id, "Newer, saved")
    #expect(await rig.documents.flushSummary(id))
    rig.world.releaseCall()
    await Self.eventually("second") { rig.world.finished.count == 2 }
    #expect(rig.documents.summary(id) == "Newer, saved")
    #expect(rig.summaryOnDisk(id) == "Newer, saved")
    let manifest = try rig.manifest(id)
    #expect(manifest.summary?.origin == .userEdited)
    #expect(manifest.summary?.sha256 == MeetingDocumentHash.sha256("Newer, saved"))
    #expect(
      rig.documents.manifest(id)?.summary?.sha256 == MeetingDocumentHash.sha256("Newer, saved"))
  }

  @Test("the current setting's problem is shown ahead of an older failure")
  func currentProblemFirst() {
    #expect(
      MeetingSummaryView.shownProblem(
        activity: .failed(.providerFailed), configuration: .noProvider)
        == .noProvider)
    #expect(
      MeetingSummaryView.shownProblem(
        activity: .failed(.providerFailed), configuration: .notForSummaries) == .notForSummaries)
    #expect(
      MeetingSummaryView.shownProblem(activity: .failed(.providerFailed), configuration: nil)
        == .providerFailed)
    #expect(
      MeetingSummaryView.shownProblem(activity: nil, configuration: .noProvider) == .noProvider)
    #expect(MeetingSummaryView.shownProblem(activity: nil, configuration: nil) == nil)
  }

  @Test("a result applied after a newer edit's save keeps the user's text, hash and origin")
  func resultAppliedAfterNewerSave() async throws {
    let base = try Rig()
    // Parks each generated result after its store write, before it is applied here.
    let gate = MeetingDocumentsOwnerTests.DebounceGate()
    defer { gate.open() }
    let documents = Rig.documents(base.store, afterGeneratedWrite: { await gate.wait() })
    let rig = try Rig(sharing: base, documents: documents)
    let id = try rig.readyMeeting()
    _ = await Self.schedule(rig, id)
    await Self.eventually("first written to disk") { gate.waiting == 1 }
    gate.open()
    await Self.eventually("first") { rig.world.finished.count == 1 }
    #expect(await documents.load(id))

    let second = MeetingDocumentsOwnerTests.DebounceGate()
    defer { second.open() }
    let late = Rig.documents(base.store, afterGeneratedWrite: { await second.wait() })
    let lateRig = try Rig(sharing: base, documents: late)
    #expect(await late.load(id))
    lateRig.owner.writeAgain(id, replacing: nil)
    // The generated write has landed on disk; its result waits to be applied.
    await Self.eventually("parked after the write") { second.waiting == 1 }
    late.setSummary(id, "Newer, saved after the write")
    #expect(await late.flushSummary(id))
    second.open()
    await Self.eventually("applied") { lateRig.world.finished.count == 1 }
    let user = MeetingDocumentHash.sha256("Newer, saved after the write")
    #expect(late.summary(id) == "Newer, saved after the write")
    #expect(late.manifest(id)?.summary?.sha256 == user)
    #expect(late.manifest(id)?.summary?.origin == .userEdited)
    #expect(lateRig.summaryOnDisk(id) == "Newer, saved after the write")
    #expect(try lateRig.manifest(id).summary?.origin == .userEdited)
  }

  // MARK: - Fingerprints (#4001 step 2b-C)

  // `fingerprintBuildsForTesting` exists in Debug builds only.
  #if DEBUG
    @Test("the transcript and name hashes are reused while the words and names are byte-identical")
    func fingerprintsReusedWhileBytesMatch() async throws {
      let rig = try Rig()
      let id = try rig.readyMeeting()
      rig.world.transcript = "You: the Caf\u{00E9} launch ships Friday"
      _ = await Self.schedule(rig, id)
      await Self.eventually("written") { rig.world.finished.count == 1 }
      #expect(await rig.documents.load(id))
      #expect(rig.owner.isOutOfDate(id) == false)
      let built = rig.owner.fingerprintBuildsForTesting
      for _ in 0..<5 { #expect(rig.owner.isOutOfDate(id) == false) }
      #expect(rig.owner.fingerprintBuildsForTesting == built, "summary keystrokes reuse the hashes")
      rig.world.model = "gpt-4.1"
      #expect(rig.owner.isOutOfDate(id), "another model is still noticed")
      #expect(rig.owner.fingerprintBuildsForTesting == built, "without hashing the words again")
      rig.world.model = "gpt-4o-mini"
      // The same words in a different Unicode form: equal to Swift's ==, different bytes, so a
      // different hash than the one the summary was written from.
      rig.world.transcript = "You: the Cafe\u{0301} launch ships Friday"
      #expect(rig.world.transcript == "You: the Caf\u{00E9} launch ships Friday")
      #expect(rig.owner.isOutOfDate(id), "different bytes are a different transcript")
      #expect(rig.owner.fingerprintBuildsForTesting == built + 1)
      rig.world.transcript = "You: the Caf\u{00E9} launch ships Friday"
      rig.world.speakerNames = ["mic:you": "Ren\u{00E9}e"]
      #expect(rig.owner.isOutOfDate(id), "a rename")
      #expect(rig.owner.fingerprintBuildsForTesting == built + 2)
      rig.world.speakerNames = ["mic:you": "You"]
      #expect(rig.owner.isOutOfDate(id) == false, "back to the words it was written from")
    }

    @Test("a meeting's hashes are dropped when its facts go away and after its attempts drain")
    func fingerprintsDroppedWithTheMeeting() async throws {
      let rig = try Rig()
      let id = try rig.readyMeeting()
      _ = await Self.schedule(rig, id)
      await Self.eventually("written") { rig.world.finished.count == 1 }
      #expect(await rig.documents.load(id))
      _ = rig.owner.isOutOfDate(id)
      var built = rig.owner.fingerprintBuildsForTesting
      rig.world.visible = false
      #expect(rig.owner.isOutOfDate(id), "facts that cannot be read are never current")
      rig.world.visible = true
      #expect(rig.owner.isOutOfDate(id) == false)
      #expect(rig.owner.fingerprintBuildsForTesting == built + 1, "hashed again after the gap")
      built = rig.owner.fingerprintBuildsForTesting
      await rig.owner.cancelAndWait(id)
      _ = rig.owner.isOutOfDate(id)
      #expect(rig.owner.fingerprintBuildsForTesting == built + 1, "dropped after the drain")
    }
  #endif

  // MARK: - Written in parts (#4044)

  @Test("the owner saves the generator's parts flag with the title-free text")
  func savesWrittenPartsFlag() async throws {
    for inParts in [false, true] {
      let rig = try Rig()
      let id = try rig.readyMeeting()
      let world = rig.world
      let owner = MeetingSummaryOwner(
        dependencies: .init(
          isEnabled: { true },
          selection: { (.appleIntelligence, "apple") },
          cloudModelList: { nil },
          prepare: { _, _, _ in
            .success(
              MeetingSummaryProviders.Prepared(
                execution: .local, window: world.window,
                complete: { _, _ in "Unused" }))
          },
          visibleTranscript: { _ in
            .init(text: world.transcript, speakerNames: world.speakerNames)
          },
          hasNoWords: { _ in false },
          isLocalTurn: { _ in true },
          wakes: nil,
          emitFinished: { world.finished.append($0) },
          log: { _ in },
          write: { _, _, _, _, _, _, _, _ in
            MeetingSummary.Written(
              text: "Title: Launch\n## Overview\nShip Friday.", inParts: inParts)
          }),
        documents: rig.documents, lane: rig.lane)

      #expect(await rig.documents.setSummaryPending(id, true))
      owner.startOwed(id)
      await Self.eventually("summary settled") { world.finished.count == 1 }
      let summary = try #require(try rig.manifest(id).summary)
      #expect(summary.writtenInParts == inParts)
      #expect(summary.writer == .model)
      #expect(rig.summaryOnDisk(id) == "## Overview\nShip Friday.")
      #expect(await rig.documents.load(id))

      rig.documents.setSummary(id, "Edited")
      #expect(await rig.documents.flushSummary(id))
      #expect(try rig.manifest(id).summary?.writtenInParts == inParts)
      #expect(try rig.manifest(id).summary?.writer == .model)

      // Hold the debounce so the quit path is the writer being tested.
      let gate = MeetingDocumentsOwnerTests.DebounceGate()
      defer { gate.open() }
      let quitting = Rig.documents(rig.store, debounce: { await gate.wait() })
      #expect(await quitting.load(id))
      quitting.setSummary(id, "Edited at quit")
      quitting.flushForQuit(deadline: .now() + .seconds(5))
      #expect(rig.summaryOnDisk(id) == "Edited at quit")
      #expect(try rig.manifest(id).summary?.writtenInParts == inParts)
      #expect(try rig.manifest(id).summary?.writer == .model)
    }
  }

  // MARK: - #4353 D9: no cloud model chosen, or a model that no longer works

  /// A ready meeting with a summary written by `gpt-4o-mini`, settled.
  private static func writtenMeeting(_ rig: Rig) async throws -> (UUID, String) {
    let id = try rig.readyMeeting()
    _ = await Self.schedule(rig, id)
    await Self.eventually("first summary written") { rig.world.finished.count == 1 }
    let saved = try #require(rig.summaryOnDisk(id))
    rig.world.finished = []
    return (id, saved)
  }

  @Test("#4353 no cloud model chosen: nothing scheduled, explained from the setting, nothing sent")
  func emptyCloudSelection() async throws {
    for provider in [LLMProvider.openAI, .gemini, .claude] {
      let rig = try Rig()
      let (id, saved) = try await Self.writtenMeeting(rig)
      let callsBefore = rig.world.calls.count
      rig.world.provider = provider
      rig.world.model = ""
      #expect(rig.owner.decide() == .unsupported, "\(provider)")
      #expect(rig.owner.configurationProblem() == .cloudNoModel(provider))
      rig.world.model = "  "
      #expect(rig.owner.configurationProblem() == .cloudNoModel(provider), "blank is none")

      // An attempt that still reaches preparation with no model (the real preparation's answer,
      // `MeetingSummaryTests.emptyCloudModelIsRefusedFirst`) ends as a setup state.
      rig.world.unavailable = .noModelChosen
      rig.owner.writeAgain(id, replacing: nil)
      await Self.eventually("settled") { rig.world.finished.count == 1 }
      #expect(
        rig.world.finished == [Self.row(.unsupported, .hosted, provider: provider)],
        "never a provider failure")
      #expect(rig.owner.activity[id] == .failed(.cloudNoModel(provider)))
      #expect(rig.world.calls.count == callsBefore, "no request")
      #expect(rig.summaryOnDisk(id) == saved, "the summary written before stays")
      #expect(try rig.manifest(id).summaryPending == nil)
    }
  }

  @Test("#4353 a gone cloud model: one call, the attempt's model named, the old summary kept")
  func goneCloudModel() async throws {
    let rig = try Rig()
    let (id, saved) = try await Self.writtenMeeting(rig)
    let callsBefore = rig.world.calls.count
    let finishesBefore = rig.world.finishes
    rig.world.callFailures = [LLMError.classified(.modelUnavailable)]
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("settled") { rig.world.finished.count == 1 }
    #expect(rig.world.calls.count == callsBefore + 1, "not retried")
    #expect(
      rig.world.finished == [Self.row(.failed, .hosted, failureReason: .cloudModelUnavailable)])
    #expect(rig.owner.activity[id] == .failed(.cloudModelUnavailable(.openAI, "gpt-4o-mini")))
    #expect(rig.summaryOnDisk(id) == saved)
    #expect(try rig.manifest(id).summary?.inputs?.providerID == LLMProvider.openAI.rawValue)
    #expect(rig.world.finishes == finishesBefore + 1, "cleanup ran once")
    #expect(try rig.manifest(id).summaryPending == nil)

    // A new choice and Write again writes, and the old problem is gone.
    rig.world.model = "gpt-new"
    rig.world.finished = []
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("rewritten") { rig.world.finished.count == 1 }
    #expect(rig.world.finished == [Self.row(.written, .hosted)])
    #expect(rig.owner.activity[id] == nil)
  }

  @Test("#4353 the failure names the model the attempt used, even after the setting changed")
  func goneModelIsTheAttemptsOwn() async throws {
    let rig = try Rig()
    let (id, saved) = try await Self.writtenMeeting(rig)
    rig.world.holdCalls = true
    rig.world.callFailures = [LLMError.classified(.modelUnavailable)]
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("call held") { rig.world.callsWaiting == 1 }
    rig.world.provider = .claude
    rig.world.model = "claude-new"
    rig.world.releaseCall()
    await Self.eventually("settled") { rig.world.finished.count == 1 }
    #expect(rig.owner.activity[id] == .failed(.cloudModelUnavailable(.openAI, "gpt-4o-mini")))
    #expect(rig.summaryOnDisk(id) == saved)
  }

  @Test("#4353 a local missing model, a rejected key and a network failure stay ordinary failures")
  func notCloudModelProblems() async throws {
    let cases: [(LLMProvider, String, MeetingSummary.Execution, [Error])] = [
      (.ollama, "llama3.2", .local, [LLMError.classified(.modelUnavailable)]),
      (.openAI, "gpt-4o-mini", .hosted, [LLMError.classified(.apiKeyRejected)]),
      (
        .openAI, "gpt-4o-mini", .hosted,
        Array(repeating: URLError(.notConnectedToInternet), count: 3)
      ),
    ]
    for (provider, model, execution, failures) in cases {
      let rig = try Rig()
      rig.world.provider = provider
      rig.world.model = model
      rig.world.execution = execution
      let (id, saved) = try await Self.writtenMeeting(rig)
      rig.world.callFailures = failures
      rig.owner.writeAgain(id, replacing: nil)
      await Self.eventually("settled") { rig.world.finished.count == 1 }
      #expect(rig.owner.activity[id] == .failed(.providerFailed), "\(provider) \(failures)")
      #expect(rig.summaryOnDisk(id) == saved)
    }
  }

  @Test("#4353 G5 a leftover audio model's 400 is a model problem; an ordinary 400 is not")
  func audioModelRejection() async throws {
    let rig = try Rig()
    rig.world.provider = .gemini
    rig.world.model = "gemini-3.5-transcribe"
    let (id, saved) = try await Self.writtenMeeting(rig)
    rig.world.callFailures = [LLMError.classified(.badRequest)]
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("settled") { rig.world.finished.count == 1 }
    #expect(
      rig.owner.activity[id] == .failed(.cloudModelUnavailable(.gemini, "gemini-3.5-transcribe")))
    #expect(rig.summaryOnDisk(id) == saved)

    let plain = try Rig()
    plain.world.provider = .gemini
    plain.world.model = "gemini-3.7-flash"
    let (plainID, plainSaved) = try await Self.writtenMeeting(plain)
    plain.world.callFailures = [LLMError.classified(.badRequest)]
    plain.owner.writeAgain(plainID, replacing: nil)
    await Self.eventually("settled") { plain.world.finished.count == 1 }
    #expect(plain.owner.activity[plainID] == .failed(.providerFailed))
    #expect(plain.summaryOnDisk(plainID) == plainSaved)
  }

  @Test("#4353 a held gone-model answer cannot touch a newer attempt or a deleted meeting")
  func heldGoneModelAnswerIsFenced() async throws {
    let rig = try Rig()
    let (id, _) = try await Self.writtenMeeting(rig)
    rig.world.holdCalls = true
    rig.world.callFailures = [LLMError.classified(.modelUnavailable)]
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("first call held") { rig.world.callsWaiting == 1 }
    rig.world.model = "gpt-new"
    rig.world.answer = "## Overview\nNewer."
    rig.owner.writeAgain(id, replacing: nil)
    // Both calls held: the older one is released first and fails, then the newer one answers.
    await Self.eventually("newer call held too") { rig.world.callsWaiting == 2 }
    rig.world.releaseCall()
    await Self.eventually("older settled") { rig.world.finished.count == 1 }
    #expect(rig.owner.activity[id] != .failed(.cloudModelUnavailable(.openAI, "gpt-4o-mini")))
    rig.world.releaseCall()
    await Self.eventually("both settled") { rig.world.finished.count == 2 }
    #expect(rig.owner.activity[id] == nil, "the older attempt's failure replaced the newer result")
    #expect(rig.summaryOnDisk(id) == "## Overview\nNewer.")

    // Deletion while a gone-model answer is held: nothing is shown or written afterwards.
    let other = try Rig()
    let (otherID, _) = try await Self.writtenMeeting(other)
    other.world.holdCalls = true
    other.world.callFailures = [LLMError.classified(.modelUnavailable)]
    other.owner.writeAgain(otherID, replacing: nil)
    await Self.eventually("held") { other.world.callsWaiting == 1 }
    async let drained: Void = other.owner.cancelAndWait(otherID)
    other.world.releaseCall()
    await drained
    #expect(other.owner.activity[otherID] == nil)
  }

  @Test(
    "#5745: manual first preview assigns AI title even with auto-summary off; replacement preview does not"
  )
  func manualFirstPreviewAssignsTitle() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.enabled = false
    rig.world.answer = "Title: Moving to Boston\n\n## Overview\nDiscussed relocating in May."
    let choice = HistoryPolishChoice(provider: .openAI, model: "gpt-4o-mini")
    rig.owner.startPreview(id, with: choice)
    // #4719: the first summary is kept automatically without opening the comparison.
    await Self.eventually("first summary saved") { rig.world.finished.count == 1 }
    #expect(rig.world.titles == ["Moving to Boston"])
    #expect(rig.world.titlesAtContentReady == [1])

    // Replacement preview must NOT assign a title.
    rig.world.answer = "Title: Relocation Followup\n\n## Overview\nUpdated summary."
    rig.owner.startPreview(id, with: choice)
    await Self.eventually("replacement candidate ready") {
      if case .comparing = rig.owner.previews[id] { return true }
      return false
    }
    guard case .comparing(let second) = rig.owner.previews[id] else {
      Issue.record("expected replacement candidate")
      return
    }
    #expect(second.replacesNoSummary == false)
    #expect(await rig.owner.keepPreview(id, candidateID: second.id))
    #expect(rig.world.titles == ["Moving to Boston"])
  }

  @Test("#5745: turning the summary setting off mid-run finishes the summary and skips AI naming")
  func offMidRunSuppressesAITitle() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.holdCalls = true
    rig.world.answer = "Title: Moving to Boston\n\n## Overview\nDiscussed relocating in May."
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("calling") { rig.world.callsWaiting == 1 }
    rig.world.enabled = false
    rig.world.releaseCall()
    await Self.eventually("finished") { rig.world.finished.count == 1 }
    #expect(rig.summaryOnDisk(id) == "## Overview\nDiscussed relocating in May.")
    #expect(rig.world.titles.isEmpty)
  }

  @Test("#5745: input changes during reference publish suppress stale preview AI naming")
  func inputChangeDuringReferencePublishSuppressesPreviewTitle() async throws {
    let rig = try Rig()
    let refGate = MeetingDocumentsOwnerTests.DebounceGate()
    defer { refGate.open() }
    rig.world.beforeSaveReferences = { await refGate.wait() }
    rig.world.answer = "Title: Moving to Boston\n\n## Overview\nDiscussed relocating in May."
    let id = try rig.readyMeeting()
    let choice = HistoryPolishChoice(provider: .claude, model: "claude-test", sendsTextOffMac: true)
    rig.owner.startPreview(id, with: choice)
    await Self.eventually("parked inside saveReferences") { refGate.waiting == 1 }
    // Speaker rename during reference persistence makes the preview inputs stale before title assignment.
    rig.world.speakerNames = ["mic:you": "Priya"]
    refGate.open()
    await Self.eventually("keep drained") {
      !rig.owner.savingFirst.contains(id) && !rig.owner.isWriting(id)
    }
    #expect(rig.summaryOnDisk(id) == "## Overview\nDiscussed relocating in May.")
    #expect(rig.world.finished == [Self.row(.written, .hosted, provider: .claude)])
    #expect(rig.world.titles.isEmpty)
  }

  @Test("#5769: subtitle saves with summary, clears on omission/excerpts, and stays on refused save")
  func subtitleLifecycle() async throws {
    let rig = try Rig()
    let id = try rig.readyMeeting()
    rig.world.answer = "Title: Therapy with Edward\nSubtitle: Discussed moving tradeoffs.\n\n## Overview\nTalked through moving."
    _ = await Self.schedule(rig, id)
    await Self.eventually("first summary") { rig.world.finished.count == 1 }
    #expect(try rig.manifest(id).summary?.subtitle == "Discussed moving tradeoffs.")

    // Replacement without a Subtitle line clears the stale subtitle to nil.
    rig.world.answer = "Title: Therapy with Edward\n\n## Overview\nUpdated without subtitle."
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("second summary") { rig.world.finished.count == 2 }
    #expect(try rig.manifest(id).summary?.subtitle == nil)

    // Title+Subtitle only fails as empty and keeps the prior summary/subtitle intact.
    rig.world.answer = "Title: Therapy\nSubtitle: First saved.\n\n## Overview\nGood."
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("third summary") { rig.world.finished.count == 3 }
    #expect(try rig.manifest(id).summary?.subtitle == "First saved.")
    rig.world.answer = "Title: Therapy\nSubtitle: Empty body."
    rig.owner.writeAgain(id, replacing: nil)
    await Self.eventually("fourth summary") { rig.world.finished.count == 4 }
    #expect(try rig.manifest(id).summary?.subtitle == "First saved.")
  }
}
