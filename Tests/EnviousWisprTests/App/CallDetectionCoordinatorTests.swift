#if DEBUG
  import AppKit
  import AVFoundation
  import Foundation
  import Testing
  import os

  @testable import EnviousWisprAppKit
  @testable import EnviousWisprAudio
  @testable import EnviousWisprCore
  @testable import EnviousWisprLivePreview
  @testable import EnviousWisprServices

  /// #4012: what the call panel shows and what its answers do. When these fail, Yes records
  /// nothing or the wrong app, No starts a recording, the tips nag or never come, or a meeting
  /// keeps recording after the call ended.
  @MainActor
  @Suite(
    "Call detection panel and answers", .tags(.productOutcome, .localParallel),
    .timeLimit(.minutes(1)))
  struct CallDetectionCoordinatorTests {
    @MainActor
    final class FakePanel: CallPromptPresenting {
      var isShowing = false
      var content: CallPromptContent?
      var actions = CallPromptActions()
      var shown: [CallPromptContent] = []

      func show(_ content: CallPromptContent, actions: CallPromptActions) {
        self.content = content
        self.actions = actions
        isShowing = true
        shown.append(content)
      }

      func hide() {
        isShowing = false
        content = nil
      }
    }

    @MainActor
    final class Rig {
      let settings: SettingsManager
      let panel = FakePanel()
      var phase: MeetingCoordinator.Phase = .idle {
        didSet {
          guard phase != oldValue else { return }
          coordinator?.meetingPhaseChanged()
        }
      }
      var starts: [CallAppFamily?] = []
      var stops = 0
      /// #4249: the reason each stop carried, and the call facts reported to the meeting.
      var stopReasons: [MeetingEndedTelemetry.StopReason] = []
      var reportedFacts: [(UUID, CallDetectionPolicy.CallFacts)] = []
      var pageShown = 0
      var modelsPageShown = 0
      var events: [MeetingCallPromptTelemetry] = []
      var clock = Date(timeIntervalSince1970: 3_000_000)
      var nextOutcome: MeetingStartFlow.Outcome?
      var userStarts: [CallAppFamily?] = []
      /// #4232: each recording's attempt, its notes state, and the meetings Open showed.
      var attempts: [UUID: UUID] = [:]
      var notes: [UUID: MeetingCoordinator.NotesFact] = [:]
      var followedAttempts: [UUID] = []
      var openedMeetings: [UUID] = []
      var callSound = false
      /// #4249: the recording's live words, as `MeetingCoordinator.liveTranscript` reports them.
      var transcript: MeetingLiveWords.Transcript?
      /// The panel's own Start goes through the real manual flow (route .menu) when true.
      var userStartsViaFlow = false
      /// The real flow stops at the call-sound explainer while true.
      var needsExplainer = false
      /// Outcomes of the panel's own Starts that went through the real flow.
      var flowOutcomes: [MeetingStartFlow.Outcome] = []
      var recordingID: UUID? {
        if case .recording(let id, _) = phase { return id }
        return nil
      }
      /// What every evidence read answers, and how many reads ran (the real async path).
      let evidenceAnswer = OSAllocatedUnfairLock<CallEvidenceReader.Evidence>(
        initialState: .unknown)
      let evidenceReads = OSAllocatedUnfairLock(initialState: 0)
      /// Explicitly supplied only by independent call-state stories; defaults invent no continuity.
      let snapshotAnswer = OSAllocatedUnfairLock<CallEvidenceReader.Snapshot?>(initialState: nil)
      var blocked = false
      /// #4893: runs inside a switch Yes's disk-space read.
      var capacityRead: (@MainActor () async -> Void)?
      var capacityReads = 0
      var dictation = false
      var polls = 0
      var polledHolders: [CallMicrophoneWatcher.Holder] = []
      var pollAmbiguous = false
      /// Runs at the end of a stop (a newer recording beginning meanwhile).
      var onStop: (@MainActor () -> Void)?
      /// Runs inside a detected Start, before it returns (detection changed meanwhile).
      var duringStart: (@MainActor () async -> Void)?
      var duringManualStart: (@MainActor () async -> Void)?
      var switchMicCheck: (@MainActor () async -> PermissionQueryOutcome<AVAuthorizationStatus>)?
      var switchMicChecks = 0
      var finishedSwitchMicChecks = 0
      var nonMicSwitchBlocked: Bool?
      var onPendingAttempt: (@MainActor () -> Void)?
      var confirmedStarts: [(CallAppFamily?, PermissionQueryOutcome<AVAuthorizationStatus>)] = []
      private(set) var coordinator: CallDetectionCoordinator!
      let manualMeetingID = UUID()
      /// The actual admission flow with fake recording effects, used by manual-fallback stories.
      lazy var manualFlow = MeetingStartFlow(
        dependencies: .init(
          isSetUp: { [unowned self] in settings.meetingOnboardingComplete },
          captureCallSound: { [unowned self] in needsExplainer },
          isExplained: { [unowned self] in !needsExplainer }, markExplained: {},
          canStart: { [unowned self] in phase == .idle },
          start: { [unowned self] _, _, family in
            userStarts.append(family)
            phase = .recording(meetingID: manualMeetingID, startedAt: clock)
            await duringManualStart?()
            return .recording(meetingID: manualMeetingID)
          },
          microphoneNeedsAsking: { false }, requestMicrophone: {}, showMeetingPage: {},
          acceptedStartNow: { [unowned self] in clock },
          acceptedStart: { [unowned self] in coordinator.acceptedStart($0) },
          settledStart: { [unowned self] in coordinator.settledStart($0, recordingID: $1) }))

      init(
        evidenceRead: (
          @Sendable (CallAppCatalog.Rule, Int32) async -> CallEvidenceReader.Evidence
        )? = nil,
        snapshotRead: (
          @Sendable (CallAppCatalog.Rule, Int32) async -> CallEvidenceReader.Snapshot
        )? = nil,
        retainedRead: (
          @Sendable (CallEvidenceReader.RetainedTarget) async -> CallEvidenceReader.Snapshot
        )? = nil
      ) throws {
        let defaults = try #require(
          TestDefaults.suite("ew.tests.4012.callDetection.\(UUID().uuidString)"))
        settings = SettingsManager(defaults: defaults)
        settings.meetingOnboardingComplete = true
        coordinator = CallDetectionCoordinator(
          dependencies: .init(
            settings: settings,
            meetingPhase: { [weak self] in self?.phase ?? .idle },
            stopMeeting: { [weak self] reason in
              guard let self else { return }
              self.stops += 1
              self.stopReasons.append(reason)
              self.phase = .idle
              self.onStop?()
            },
            requestStart: { [weak self] family in
              guard let self else { return .notIdle }
              self.starts.append(family)
              await self.duringStart?()
              if let outcome = self.nextOutcome { return outcome }
              let id = UUID()
              self.attempts[id] = UUID()
              self.phase = .recording(meetingID: id, startedAt: self.clock)
              return .started(.recording(meetingID: id))
            },
            startByUser: { [weak self] family in
              guard let self else { return .notIdle }
              if self.userStartsViaFlow {
                let outcome = await self.manualFlow.requestStart(
                  from: .menu, callApp: family, fromCallPanel: true)
                self.flowOutcomes.append(outcome)
                return outcome
              }
              self.userStarts.append(family)
              return self.nextOutcome ?? .notIdle
            },
            detectedStartIsBlocked: { [weak self] in self?.blocked ?? true },
            refreshStartCapacity: { [weak self] in
              self?.capacityReads += 1
              await self?.capacityRead?()
            },
            dictationActive: { [weak self] in self?.dictation ?? false },
            showMeetingPage: { [weak self] in self?.pageShown += 1 },
            showMeetingModels: { [weak self] in self?.modelsPageShown += 1 },
            emit: { [weak self] in self?.events.append($0) },
            snapshot: { [evidenceAnswer, evidenceReads, snapshotAnswer] rule, pid, retained in
              evidenceReads.withLock { $0 += 1 }
              if let retained, let retainedRead { return await retainedRead(retained) }
              if let snapshotRead { return await snapshotRead(rule, pid) }
              if let snapshot = snapshotAnswer.withLock({ $0 }) { return snapshot }
              let answer =
                if let evidenceRead { await evidenceRead(rule, pid) } else {
                  evidenceAnswer.withLock { $0 }
                }
              return Self.snapshotValue(rule: rule, pid: pid, evidence: answer)
            },
            now: { [weak self] in self?.clock ?? Date() },
            makePresenter: { [panel] in panel },
            pollMicrophone: { [weak self] in
              guard let self else { return }
              self.polls += 1
              self.coordinator.deliverWatcherReading(
                self.polledHolders, ambiguous: self.pollAmbiguous)
            },
            pendingAttemptID: { [weak self] meetingID in
              self?.onPendingAttempt?()
              return self?.attempts[meetingID]
            },
            notesFollowUp: { [weak self] meetingID, attempt in
              guard let self else { return .ended }
              self.followedAttempts.append(attempt)
              guard self.attempts[meetingID] == attempt else { return .ended }
              return self.notes[meetingID] ?? .writing
            },
            showMeeting: { [weak self] in self?.openedMeetings.append($0) },
            callSoundCaptured: { [weak self] in
              guard let self, self.recordingID == $0 else { return false }
              return self.callSound
            },
            liveTranscript: { [weak self] in self?.transcript },
            wallNow: { [weak self] in self?.clock ?? Date() },
            noteCallFacts: { [weak self] in self?.reportedFacts.append(($0, $1)) },
            checkSwitchMicrophone: { [weak self] in
              guard let self else { return .cancelled }
              self.switchMicChecks += 1
              defer { self.finishedSwitchMicChecks += 1 }
              if let switchMicCheck = self.switchMicCheck {
                return await switchMicCheck()
              }
              return .value(.authorized)
            },
            switchStartIsBlockedIgnoringMicrophone: { [weak self] in
              self?.nonMicSwitchBlocked ?? self?.blocked ?? true
            },
            requestConfirmedStart: { [weak self] family, microphone in
              guard let self else { return .notIdle }
              self.confirmedStarts.append((family, microphone))
              self.starts.append(family)
              await self.duringStart?()
              if let outcome = self.nextOutcome { return outcome }
              let id = UUID()
              self.attempts[id] = UUID()
              self.phase = .recording(meetingID: id, startedAt: self.clock)
              return .started(.recording(meetingID: id))
            }))
      }

      /// One faked Zoom process with its meeting window open, the microphone `input`.
      func zoom(_ input: CallMicrophoneWatcher.Input, pid: Int32 = 900_001) {
        coordinator.simulate([
          .init(
            holder: .init(pid: pid, bundleID: "us.zoom.xos", input: input),
            evidence: .call(family: .zoom, room: "pid-\(pid)"))
        ])
      }

      /// Explicit readiness for legacy panel/answer stories, without inventing call-state proof.
      func zoomReady(_ input: CallMicrophoneWatcher.Input = .active, pid: Int32 = 900_001) {
        zoom(input, pid: pid)
        advance(CallDetectionPolicy.questionReadiness)
        zoom(input, pid: pid)
      }

      /// A vendor-neutral completed snapshot through the real asynchronous coordinator path.
      /// This validates transport/policy, not the native vendor reader.
      func proof(
        _ continuity: CallEvidenceReader.Continuity, input: CallMicrophoneWatcher.Input = .active,
        rule: CallAppCatalog.Rule = .callWindow(.zoom),
        family: CallAppFamily = .zoom, room: String = "owned-call"
      ) async {
        snapshotAnswer.withLock {
          $0 = Self.snapshotValue(
            rule: rule, pid: 900_010,
            evidence: .call(family: family, room: room), continuity: continuity)
        }
        guard let owner = Self.snapshotValue(rule: rule, pid: 900_010, evidence: .unknown).owner
        else {
          Issue.record("snapshot fixture requires an explicit owner")
          return
        }
        reading(owner.bundleIdentifier, input)
        #expect(
          await settleUntilObserved { !self.coordinator.evidenceReadPendingForTesting },
          "explicit snapshot must reach policy before asserting its outcome")
      }

      func ongoingZoom() async {
        await proof(.ongoing(family: .zoom, room: "owned-call"))
        advance(CallDetectionPolicy.questionReadiness)
        coordinator.stepForTesting()
      }

      func endedZoom() async {
        await proof(.ended(family: .zoom, room: "owned-call"), input: .inactive)
      }

      func advance(_ seconds: TimeInterval) { clock = clock.addingTimeInterval(seconds) }

      /// A real watcher reading for one Teams or Zoom process, through the evidence reads.
      func reading(_ bundleID: String, _ input: CallMicrophoneWatcher.Input, pid: Int32 = 900_010) {
        polledHolders = [.init(pid: pid, bundleID: bundleID, input: input)]
        coordinator.deliverWatcherReading(polledHolders)
      }

      func press(_ button: String) -> Bool { coordinator.press(button) }

      func wireSettingsCallbacks() {
        settings.onChange = { [weak coordinator] key in
          if key == .meetingOnboardingComplete || key == .meetingCallDetection
            || key == .meetingCallAppsOff || key == .meetingCallNoTimestamps
            || key == .meetingCallFirstTipShown
          {
            coordinator?.settingsChanged()
          }
        }
      }

      nonisolated static func snapshotValue(
        rule: CallAppCatalog.Rule, pid: Int32, evidence: CallEvidenceReader.Evidence,
        continuity: CallEvidenceReader.Continuity = .unknown, birth: UInt64 = 100
      ) -> CallEvidenceReader.Snapshot {
        let bundle: String
        switch rule {
        case .callApp(let family), .callWindow(let family):
          bundle = CallAppCatalog.nativeApps.first { $0.family == family }?.appBundleIDs.first ?? ""
        case .customApp(let id):
          bundle = id
        case .browser(let browser): bundle = browser.appBundleIDs.first ?? ""
        }
        return .init(
          startEvidence: evidence, continuity: continuity,
          owner: .init(
            pid: pid, bundleIdentifier: bundle, birthSeconds: birth, birthMicroseconds: 1))
      }
    }

    /// Lets every Start and Stop task the press began run, so "nothing started" is observed
    /// after them, not before.
    func settleStarts() async {
      for _ in 0..<20 { await Task.yield() }
    }

    private func heldReadGate() -> (
      stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation
    ) {
      let gate = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
      // deadline-fallback: fixture cleanup only; never used as a timing assertion.
      DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
        gate.continuation.yield(())
        gate.continuation.finish()
      }
      return gate
    }

    @Test(
      "Yes refresh follows the matching active microphone source, including a handoff in its poll",
      arguments: [false, true])
    func yesRefreshFollowsCurrentActiveSource(handoffInPoll: Bool) async throws {
      let laterReads = heldReadGate()
      defer {
        laterReads.continuation.yield(())
        laterReads.continuation.finish()
      }
      let afterPress = OSAllocatedUnfairLock(initialState: (enabled: false, pids: [Int32]()))
      let rig = try Rig(snapshotRead: { rule, pid in
        let index = afterPress.withLock { state -> Int? in
          guard state.enabled else { return nil }
          state.pids.append(pid)
          return state.pids.count
        }
        // Only the requested fresh read completes before the answer. Ordinary later
        // work cannot accidentally restore the other holder's discarded start proof.
        if let index, index > 1 { for await _ in laterReads.stream { break } }
        return Rig.snapshotValue(
          rule: rule, pid: 900_100,
          evidence: .call(family: .zoom, room: "handoff-call"),
          continuity: .ongoing(family: .zoom, room: "handoff-call"))
      })
      defer { rig.coordinator.shutDown() }
      let older: Int32 = 900_010
      let newer: Int32 = 900_011
      rig.coordinator.enablePollingForTesting()
      rig.polledHolders = [
        .init(pid: older, bundleID: "us.zoom.xos", input: .active),
        .init(pid: newer, bundleID: "us.zoom.xos", input: .active),
      ]
      rig.coordinator.deliverWatcherReading(rig.polledHolders)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.polledHolders = [
        .init(pid: older, bundleID: "us.zoom.xos", input: handoffInPoll ? .active : .inactive),
        .init(pid: newer, bundleID: "us.zoom.xos", input: handoffInPoll ? .inactive : .active),
      ]
      rig.coordinator.deliverWatcherReading(rig.polledHolders)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content.testName == "ask:Zoom")
      #expect(
        rig.coordinator.inputForTesting?.continuity.compactMap(\.owner).allSatisfy {
          $0.pid == 900_100
        } == true)
      // In the timing control, the displayed question still reflects the older active
      // holder. The required fresh poll supplies the handoff, not a second click.
      rig.polledHolders = [
        .init(pid: older, bundleID: "us.zoom.xos", input: .inactive),
        .init(pid: newer, bundleID: "us.zoom.xos", input: .active),
      ]
      afterPress.withLock { $0.enabled = true }
      #expect(rig.press("yes"))
      #expect(
        await settleUntilObserved { rig.starts == [.zoom] },
        "one Yes must start from current active proof without waiting for later ordinary reads")
      #expect(rig.polls == 1)
      #expect(afterPress.withLock { $0.pids.first } == newer)
      #expect(
        rig.coordinator.inputForTesting?.holders.contains {
          $0.pid == newer && $0.input == .active
            && $0.evidence == .call(family: .zoom, room: "handoff-call")
        } == true)
      laterReads.continuation.yield(())
      laterReads.continuation.finish()
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      #expect(rig.starts == [.zoom])
      guard case .recording = rig.phase else {
        Issue.record("Yes must settle as recording")
        return
      }
    }

    @Test(
      "Yes refresh waits for the current request, not unrelated later batch work",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/4142"))
    func yesRefreshDoesNotWaitForUnrelatedBatch() async throws {
      let browser = heldReadGate()
      let slack = heldReadGate()
      defer {
        browser.continuation.yield(())
        browser.continuation.finish()
        slack.continuation.yield(())
        slack.continuation.finish()
      }
      let browserEntered = OSAllocatedUnfairLock(initialState: false)
      let zoomReads = OSAllocatedUnfairLock(initialState: 0)
      let rig = try Rig(snapshotRead: { rule, pid in
        switch rule {
        case .browser:
          browserEntered.withLock { $0 = true }
          for await _ in browser.stream { break }
          return Rig.snapshotValue(rule: rule, pid: pid, evidence: .none)
        case .callWindow(.slack):
          for await _ in slack.stream { break }
          return Rig.snapshotValue(rule: rule, pid: pid, evidence: .none)
        default:
          zoomReads.withLock { $0 += 1 }
          return Rig.snapshotValue(
            rule: rule, pid: pid,
            evidence: .call(family: .zoom, room: "wanted"),
            continuity: .ongoing(family: .zoom, room: "wanted"))
        }
      })
      rig.polledHolders = [
        .init(pid: 900_010, bundleID: "us.zoom.xos", input: .active),
        .init(pid: 900_011, bundleID: "com.google.chrome", input: .active),
        .init(pid: 900_012, bundleID: "com.tinyspeck.slackmacgap", input: .active),
      ]
      rig.coordinator.enablePollingForTesting()
      rig.coordinator.deliverWatcherReading(rig.polledHolders)
      #expect(await settleUntilObserved { browserEntered.withLock { $0 } })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(
        await settleUntilObserved {
          browserEntered.withLock { $0 } && rig.panel.content.testName == "ask:Zoom"
        })
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.coordinator.refreshPendingForTesting })
      #expect(rig.press("yes"), "a repeated click is coalesced while the same refresh is pending")
      browser.continuation.yield(())
      browser.continuation.finish()
      #expect(
        await settleUntilObserved { rig.starts == [.zoom] },
        "Yes must not await the later held Slack request")
      #expect(zoomReads.withLock { $0 } >= 2, "the intended call needs one fresh read before Start")
      slack.continuation.yield(())
      slack.continuation.finish()
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      #expect(rig.starts.count == 1)
    }

    private func releaseWorker(_ lane: CallEvidenceRead.Lane, gate: DispatchSemaphore) async -> Bool
    {
      let acknowledged = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
      defer { acknowledged.continuation.finish() }
      lane.queue.async {
        acknowledged.continuation.yield(true)
        acknowledged.continuation.finish()
      }
      // deadline-fallback: missing queue reconciliation fails instead of hanging the test.
      DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
        acknowledged.continuation.yield(false)
        acknowledged.continuation.finish()
      }
      gate.signal()
      for await value in acknowledged.stream { return value }
      return false
    }

    @Test(
      "After the occupied lane releases, round robin gives the later healthy source a real read")
    func recoveredLaneIsFairToLaterSource() async throws {
      let lane = CallEvidenceRead.Lane()
      let slow = DispatchSemaphore(value: 0)
      defer { slow.signal() }
      let slowEntries = OSAllocatedUnfairLock(initialState: 0)
      let healthyEntries = OSAllocatedUnfairLock(initialState: 0)
      let rig = try Rig(snapshotRead: { rule, pid in
        let frozen = rule == .callWindow(.zoom)
        return await CallEvidenceRead.boundedSnapshot(
          rule: rule, pid: pid,
          bound: frozen ? .zero : .seconds(10), lane: lane,
          read: { _, _ in
            if frozen {
              slowEntries.withLock { $0 += 1 }
              // deadline-fallback: deliberately occupied physical lane, released by the fixture.
              _ = slow.wait(timeout: .now() + 30)
              return Rig.snapshotValue(rule: rule, pid: pid, evidence: .none)
            }
            healthyEntries.withLock { $0 += 1 }
            return Rig.snapshotValue(
              rule: rule, pid: pid,
              evidence: .call(family: .googleMeet, room: "abc-defg-hij"),
              continuity: .ongoing(family: .googleMeet, room: "abc-defg-hij"))
          })
      })
      let zoom = CallMicrophoneWatcher.Holder(pid: 900_010, bundleID: "us.zoom.xos", input: .active)
      let chrome = CallMicrophoneWatcher.Holder(
        pid: 900_011, bundleID: "com.google.chrome", input: .active)
      rig.coordinator.deliverWatcherReading([zoom, chrome])
      #expect(
        await settleUntilObserved {
          slowEntries.withLock { $0 == 1 } && !rig.coordinator.evidenceReadPendingForTesting
            && rig.coordinator.inputForTesting?.continuity.count == 2
        })
      #expect(healthyEntries.withLock { $0 } == 0, "busy is not an actual healthy reader entry")
      #expect(await releaseWorker(lane, gate: slow))
      #expect(!lane.reading.withLock { $0 })
      rig.advance(1)
      // Reordering the microphone list must not reset the persistent source cursor.
      rig.coordinator.deliverWatcherReading([chrome, zoom])
      #expect(
        await settleUntilObserved {
          healthyEntries.withLock { $0 >= 1 } && !rig.coordinator.evidenceReadPendingForTesting
        })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content.testName == "ask:Google Meet")
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      #expect(await releaseWorker(lane, gate: slow))
      #expect(
        rig.coordinator.inputForTesting?.continuity.contains {
          $0.value == .ongoing(family: .googleMeet, room: "abc-defg-hij")
        } == true)
    }

    @Test(
      "Ambiguous startup polls actively, fractional ticks avoid extra AX and no-call polling stays slow"
    )
    func livePollingCadenceUsesFrameState() throws {
      let rig = try Rig()
      rig.pollAmbiguous = true
      rig.coordinator.tickForTesting()
      #expect(rig.polls == 1)
      rig.advance(0.5)
      rig.coordinator.tickForTesting()
      #expect(rig.polls == 1)
      rig.advance(0.5)
      rig.coordinator.tickForTesting()
      #expect(rig.polls == 2, "complete but ambiguous empty startup still needs active polling")
      rig.pollAmbiguous = false
      rig.advance(1)
      rig.coordinator.tickForTesting()
      #expect(rig.polls == 3)
      rig.advance(9)
      rig.coordinator.tickForTesting()
      #expect(rig.polls == 3)
      rig.advance(1)
      rig.coordinator.tickForTesting()
      #expect(rig.polls == 4)
      #expect(rig.evidenceReads.withLock { $0 } == 0)
      rig.coordinator.shutDown()
    }

    @Test(
      "A due microphone poll runs while UI evidence is pending without starting parallel AX work")
    func microphonePollingContinuesDuringRead() async throws {
      let gate = heldReadGate()
      defer {
        gate.continuation.yield(())
        gate.continuation.finish()
      }
      let entered = OSAllocatedUnfairLock(initialState: false)
      let rig = try Rig(snapshotRead: { rule, pid in
        entered.withLock { $0 = true }
        for await _ in gate.stream { break }
        return Rig.snapshotValue(
          rule: rule, pid: pid,
          evidence: .call(family: .zoom, room: "same-call"))
      })
      rig.coordinator.enablePollingForTesting()
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { entered.withLock { $0 } })
      rig.advance(0.5)
      rig.coordinator.tickForTesting()
      #expect(rig.polls == 0)
      rig.advance(0.5)
      rig.coordinator.tickForTesting()
      #expect(rig.polls == 1)
      #expect(rig.coordinator.inputForTesting?.sequence == 2)
      #expect(rig.evidenceReads.withLock { $0 } == 1)
      gate.continuation.yield(())
      gate.continuation.finish()
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
    }

    @Test("A No during a held Yes refresh invalidates the captured token and prevents a late Start")
    func replacedQuestionCannotStartAfterRefresh() async throws {
      let lane = CallEvidenceRead.Lane()
      let gate = DispatchSemaphore(value: 0)
      defer { gate.signal() }
      let reads = OSAllocatedUnfairLock(initialState: 0)
      let entered = OSAllocatedUnfairLock(initialState: false)
      let rig = try Rig(snapshotRead: { rule, pid in
        let index = reads.withLock {
          $0 += 1
          return $0
        }
        if index == 2 {
          return await CallEvidenceRead.boundedSnapshot(
            rule: rule, pid: pid, bound: .seconds(10), lane: lane,
            read: { _, _ in
              entered.withLock { $0 = true }
              // deadline-fallback: cancellation must not hide a late real-worker result.
              _ = gate.wait(timeout: .now() + 30)
              return Rig.snapshotValue(
                rule: rule, pid: pid,
                evidence: .call(family: .zoom, room: "wanted"))
            })
        }
        return Rig.snapshotValue(
          rule: rule, pid: pid,
          evidence: .call(family: .zoom, room: "wanted"))
      })
      rig.coordinator.enablePollingForTesting()
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(
        await settleUntilObserved {
          rig.panel.content.testName == "ask:Zoom" && !rig.coordinator.evidenceReadPendingForTesting
        })
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { entered.withLock { $0 } })
      #expect(rig.press("no"))
      gate.signal()
      #expect(
        await settleUntilObserved {
          !rig.coordinator.refreshPendingForTesting
            && !rig.coordinator.evidenceReadPendingForTesting
        })
      #expect(rig.starts.isEmpty)
      #expect(rig.events.contains { $0.answer == .no })
    }

    @Test("Yes on a newer question is preserved while an obsolete question's refresh finishes")
    func newerQuestionYesIsNotLost() async throws {
      let lane = CallEvidenceRead.Lane()
      let gate = DispatchSemaphore(value: 0)
      defer { gate.signal() }
      let zoomReads = OSAllocatedUnfairLock(initialState: 0)
      let teamsReads = OSAllocatedUnfairLock(initialState: 0)
      let held = OSAllocatedUnfairLock(initialState: false)
      let holdNextZoom = OSAllocatedUnfairLock(initialState: false)
      let rig = try Rig(snapshotRead: { rule, pid in
        if rule == .callApp(.teams) {
          teamsReads.withLock { $0 += 1 }
          return Rig.snapshotValue(
            rule: rule, pid: pid,
            evidence: .call(family: .teams, room: "call-b"),
            continuity: .ongoing(family: .teams, room: "call-b"))
        }
        zoomReads.withLock { $0 += 1 }
        if holdNextZoom.withLock({
          let hold = $0
          $0 = false
          return hold
        }) {
          return await CallEvidenceRead.boundedSnapshot(
            rule: rule, pid: pid, bound: .seconds(10), lane: lane,
            read: { _, _ in
              held.withLock { $0 = true }
              // deadline-fallback: hold the obsolete request through actual worker completion.
              _ = gate.wait(timeout: .now() + 30)
              return Rig.snapshotValue(
                rule: rule, pid: pid,
                evidence: .call(family: .zoom, room: "call-a"))
            })
        }
        return Rig.snapshotValue(
          rule: rule, pid: pid,
          evidence: .call(family: .zoom, room: "call-a"))
      })
      rig.polledHolders = [
        .init(pid: 900_010, bundleID: "us.zoom.xos", input: .active),
        .init(pid: 900_011, bundleID: "com.microsoft.teams2", input: .active),
      ]
      rig.coordinator.enablePollingForTesting()
      rig.coordinator.deliverWatcherReading(rig.polledHolders)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content.testName == "ask:Zoom")
      rig.advance(CallDetectionPolicy.questionInterval - 0.5)
      rig.coordinator.deliverWatcherReading(rig.polledHolders)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      holdNextZoom.withLock { $0 = true }
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { held.withLock { $0 } })
      rig.advance(0.5)
      #expect(rig.press("no"))
      rig.polledHolders = [.init(pid: 900_011, bundleID: "com.microsoft.teams2", input: .active)]
      rig.coordinator.deliverWatcherReading(rig.polledHolders)
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(await settleUntilObserved { rig.panel.content.testName == "ask:Microsoft Teams" })
      #expect(rig.press("yes"))
      gate.signal()
      #expect(
        await settleUntilObserved { rig.starts == [.teams] },
        "the newer claimed Yes needs no second click after the obsolete refresh completes")
      #expect(teamsReads.withLock { $0 } >= 2)
      #expect(rig.starts.count == 1)
      #expect(
        await settleUntilObserved {
          !rig.coordinator.refreshPendingForTesting
            && !rig.coordinator.evidenceReadPendingForTesting
        })
    }

    @Test("An arriving source cannot restart a captured cycle ahead of a tracked retained call")
    func arrivalsDoNotStarveRetainedTarget() async throws {
      let browser = heldReadGate()
      let slack = heldReadGate()
      defer {
        browser.continuation.yield(())
        browser.continuation.finish()
        slack.continuation.yield(())
        slack.continuation.finish()
      }
      let browserEntered = OSAllocatedUnfairLock(initialState: false)
      let rig = try Rig(
        snapshotRead: { rule, pid in
          if case .browser = rule {
            browserEntered.withLock { $0 = true }
            for await _ in browser.stream { break }
            return Rig.snapshotValue(rule: rule, pid: pid, evidence: .none)
          }
          if rule == .callWindow(.slack) {
            for await _ in slack.stream { break }
            return Rig.snapshotValue(rule: rule, pid: pid, evidence: .none)
          }
          return Rig.snapshotValue(
            rule: rule, pid: pid,
            evidence: .call(family: .zoom, room: "tracked"),
            continuity: .ongoing(family: .zoom, room: "tracked"))
        },
        retainedRead: { target in
          .init(
            startEvidence: .unknown,
            continuity: .ongoing(family: target.family, room: target.room), owner: target.owner)
        })
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(
        await settleUntilObserved {
          rig.panel.content.testName == "ask:Zoom" && !rig.coordinator.evidenceReadPendingForTesting
        })
      rig.advance(1)
      let chrome = CallMicrophoneWatcher.Holder(
        pid: 900_011, bundleID: "com.google.chrome", input: .active)
      rig.coordinator.deliverWatcherReading([chrome])
      #expect(await settleUntilObserved { browserEntered.withLock { $0 } })
      rig.coordinator.deliverWatcherReading([
        .init(pid: 900_012, bundleID: "com.tinyspeck.slackmacgap", input: .active), chrome,
      ])
      browser.continuation.yield(())
      browser.continuation.finish()
      #expect(
        await settleUntilObserved {
          rig.coordinator.inputForTesting?.continuity.contains {
            $0.retainedTarget?.family == .zoom
              && $0.value == .ongoing(family: .zoom, room: "tracked")
          } == true
        })
      slack.continuation.yield(())
      slack.continuation.finish()
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
    }

    @Test("Switch completion refreshes its captured room after stop changes the current page")
    func switchRefreshDoesNotBorrowChangedPage() async throws {
      let gate = heldReadGate()
      defer {
        gate.continuation.yield(())
        gate.continuation.finish()
      }
      let stopped = OSAllocatedUnfairLock(initialState: false)
      let afterStop = OSAllocatedUnfairLock(initialState: 0)
      let rig = try Rig(snapshotRead: { rule, pid in
        if stopped.withLock({ $0 }) {
          let index = afterStop.withLock {
            $0 += 1
            return $0
          }
          if index == 1 { for await _ in gate.stream { break } }
          return Rig.snapshotValue(
            rule: rule, pid: pid,
            evidence: .call(family: .googleMeet, room: "xyz-wxyz-xyz"),
            continuity: .ongoing(family: .googleMeet, room: "xyz-wxyz-xyz"))
        }
        return Rig.snapshotValue(
          rule: rule, pid: pid,
          evidence: .call(family: .googleMeet, room: "abc-defg-hij"),
          continuity: .ongoing(family: .googleMeet, room: "abc-defg-hij"))
      })
      rig.phase = .recording(meetingID: UUID(), startedAt: rig.clock)
      rig.coordinator.enablePollingForTesting()
      rig.onStop = { [weak rig] in
        stopped.withLock { $0 = true }
        rig?.reading("com.google.chrome", .active)
      }
      rig.reading("com.google.chrome", .active)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(
        await settleUntilObserved {
          rig.panel.content.testName == "switchMeeting:Google Meet"
            && !rig.coordinator.evidenceReadPendingForTesting
        })
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { afterStop.withLock { $0 == 1 } })
      gate.continuation.yield(())
      gate.continuation.finish()
      #expect(
        await settleUntilObserved {
          afterStop.withLock { $0 >= 2 } && !rig.coordinator.refreshPendingForTesting
        })
      #expect(afterStop.withLock { $0 } >= 2, "switch completion needs its own fresh target read")
      #expect(rig.stops == 1 && rig.starts.isEmpty)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      #expect(
        rig.coordinator.inputForTesting?.holders.first?.evidence
          == .call(family: .googleMeet, room: "xyz-wxyz-xyz"))
    }

    @Test(
      "Wake keeps a missing-microphone recording's verified end-query route without keeping old proof"
    )
    func wakeKeepsRetainedEndMonitoring() async throws {
      let answer = OSAllocatedUnfairLock<CallEvidenceReader.Continuity>(
        initialState: .ongoing(family: .zoom, room: "wake-call"))
      let rig = try Rig(
        snapshotRead: { rule, pid in
          Rig.snapshotValue(
            rule: rule, pid: pid,
            evidence: .call(family: .zoom, room: "wake-call"),
            continuity: .ongoing(family: .zoom, room: "wake-call"))
        },
        retainedRead: { target in
          Rig.snapshotValue(
            rule: target.rule, pid: target.owner.pid, evidence: .none,
            continuity: answer.withLock { $0 })
        })
      defer { rig.coordinator.shutDown() }
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.startByItself.rawValue
      rig.polledHolders = [.init(pid: 900_010, bundleID: "us.zoom.xos", input: .active)]
      // Registers the production wake observer; the injected poll never starts Core Audio.
      rig.coordinator.start()
      #expect(
        await settleUntilObserved {
          rig.starts == [.zoom] && !rig.coordinator.evidenceReadPendingForTesting
        })
      guard case .recording = rig.phase else {
        Issue.record("Expected owned recording")
        return
      }
      let ownedPhase = rig.phase
      rig.polledHolders = []
      rig.advance(1)
      rig.coordinator.deliverWatcherReading([])
      #expect(
        await settleUntilObserved {
          rig.coordinator.inputForTesting?.continuity.last?.retainedTarget != nil
            && !rig.coordinator.evidenceReadPendingForTesting
        })
      // A single pre-wake ended observation must not survive as confirmation.
      answer.withLock { $0 = .ended(family: .zoom, room: "wake-call") }
      rig.advance(1)
      rig.coordinator.deliverWatcherReading([])
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      let old = try #require(rig.coordinator.inputForTesting?.continuity.last)
      #expect(old.value == .ended(family: .zoom, room: "wake-call"))
      answer.withLock { $0 = .ongoing(family: .zoom, room: "wake-call") }
      NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
      #expect(rig.coordinator.inputForTesting?.holders.isEmpty == true)
      #expect(rig.coordinator.inputForTesting?.continuity.isEmpty == true)
      #expect(
        await settleUntilObserved {
          guard let fresh = rig.coordinator.inputForTesting?.continuity.last else { return false }
          return fresh.id > old.id && fresh.retainedTarget == old.retainedTarget
            && fresh.owner == old.owner && fresh.value == .ongoing(family: .zoom, room: "wake-call")
            && !rig.coordinator.evidenceReadPendingForTesting
        }, "a new retained result must reach Policy after wake, not just enter the reader")
      #expect(rig.starts == [.zoom] && rig.stops == 0)
      #expect(rig.phase == ownedPhase)
      rig.advance(CallDetectionPolicy.wakeHoldoff - 1)
      rig.coordinator.stepForTesting()
      #expect(rig.stops == 0 && rig.panel.content.testName != "countdown:10")
      rig.advance(2)
      answer.withLock { $0 = .ended(family: .zoom, room: "wake-call") }
      rig.coordinator.deliverWatcherReading([])
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      let firstEnd = try #require(rig.coordinator.inputForTesting?.continuity.last)
      #expect(firstEnd.id > old.id && firstEnd.beganAt == rig.clock)
      #expect(rig.panel.content.testName != "countdown:10")
      rig.advance(1.6)
      rig.coordinator.deliverWatcherReading([])
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      #expect(rig.coordinator.inputForTesting?.continuity.last?.id != firstEnd.id)
      #expect(rig.panel.content.testName == "countdown:10")
      for _ in 0..<10 {
        rig.advance(1)
        rig.coordinator.deliverWatcherReading([])
        #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      }
      #expect(await settleUntilObserved { rig.stops == 1 && rig.phase == .idle })
      #expect(rig.starts == [.zoom])
    }

    @Test("Wake cannot accept a replaced retained owner as the recorded call's end")
    func wakeRejectsReplacedRetainedOwner() async throws {
      let replaced = OSAllocatedUnfairLock(initialState: false)
      let rig = try Rig(
        snapshotRead: { rule, pid in
          Rig.snapshotValue(
            rule: rule, pid: pid,
            evidence: .call(family: .zoom, room: "owned-call"),
            continuity: .ongoing(family: .zoom, room: "owned-call"))
        },
        retainedRead: { target in
          let changed = replaced.withLock { $0 }
          return Rig.snapshotValue(
            rule: target.rule, pid: target.owner.pid, evidence: .none,
            continuity: changed
              ? .ended(family: .zoom, room: "owned-call")
              : .ongoing(family: .zoom, room: "owned-call"),
            birth: changed ? 101 : 100)
        })
      defer { rig.coordinator.shutDown() }
      rig.coordinator.enablePollingForTesting()
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      let ownedPhase = rig.phase
      rig.polledHolders = []
      rig.coordinator.deliverWatcherReading([])
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      let old = try #require(rig.coordinator.inputForTesting?.continuity.last)
      replaced.withLock { $0 = true }
      rig.coordinator.wakeForTesting()
      #expect(
        await settleUntilObserved {
          guard let fresh = rig.coordinator.inputForTesting?.continuity.last else { return false }
          return fresh.id > old.id && fresh.value == .unknown && fresh.owner == nil
            && fresh.retainedTarget == old.retainedTarget
            && !rig.coordinator.evidenceReadPendingForTesting
        })
      rig.advance(CallDetectionPolicy.wakeHoldoff + 2)
      rig.coordinator.deliverWatcherReading([])
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      #expect(rig.stops == 0 && rig.starts == [.zoom] && rig.phase == ownedPhase)
      #expect(rig.panel.content.testName != "countdown:10")
      #expect(rig.coordinator.inputForTesting?.holders.isEmpty == true)
    }

    @Test(
      "Wake rejects the old held read and consumes a new retained result after its slot returns")
    func wakeRejectsHeldOldCompletion() async throws {
      let oldGate = heldReadGate()
      defer {
        oldGate.continuation.yield(())
        oldGate.continuation.finish()
      }
      let state = OSAllocatedUnfairLock(
        initialState: (hold: false, entered: false, returned: false))
      let rig = try Rig(
        snapshotRead: { rule, pid in
          Rig.snapshotValue(
            rule: rule, pid: pid,
            evidence: .call(family: .zoom, room: "owned-call"),
            continuity: .ongoing(family: .zoom, room: "owned-call"))
        },
        retainedRead: { target in
          let held = state.withLock { value -> Bool in
            guard value.hold, !value.entered else { return false }
            value.entered = true
            return true
          }
          if held {
            for await _ in oldGate.stream { break }
            state.withLock { $0.returned = true }
          }
          return Rig.snapshotValue(
            rule: target.rule, pid: target.owner.pid, evidence: .none,
            continuity: held
              ? .ended(family: .zoom, room: "owned-call")
              : .ongoing(family: .zoom, room: "owned-call"))
        })
      defer { rig.coordinator.shutDown() }
      rig.coordinator.enablePollingForTesting()
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      let ownedPhase = rig.phase
      rig.polledHolders = []
      rig.coordinator.deliverWatcherReading([])
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      let old = try #require(rig.coordinator.inputForTesting?.continuity.last)
      state.withLock { $0.hold = true }
      rig.advance(1)
      rig.coordinator.deliverWatcherReading([])
      #expect(await settleUntilObserved { state.withLock { $0.entered } })
      rig.coordinator.wakeForTesting()
      oldGate.continuation.yield(())
      oldGate.continuation.finish()
      #expect(
        await settleUntilObserved {
          guard let fresh = rig.coordinator.inputForTesting?.continuity.last else { return false }
          return state.withLock { $0.returned } && !rig.coordinator.evidenceReadPendingForTesting
            && fresh.id > old.id && fresh.value == .ongoing(family: .zoom, room: "owned-call")
        }, "negative assertions follow old completion and the new policy-consumed result")
      #expect(
        rig.coordinator.inputForTesting?.continuity.allSatisfy {
          $0.value != .ended(family: .zoom, room: "owned-call")
        } == true)
      #expect(rig.phase == ownedPhase && rig.stops == 0 && rig.starts == [.zoom])
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.off.rawValue
      rig.coordinator.tickForTesting()
      #expect(rig.coordinator.inputForTesting?.continuity.isEmpty == true)
      let readCount = rig.evidenceReads.withLock { $0 }
      rig.coordinator.shutDown()
      rig.coordinator.wakeForTesting()
      rig.coordinator.deliverWatcherReading([])
      #expect(rig.evidenceReads.withLock { $0 } == readCount)
      #expect(rig.phase == ownedPhase && rig.stops == 0)
    }

    @Test(
      "A tracked call still receives continuity when its microphone holder disappears",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/4142"))
    func missingHolderStillReceivesContinuity() async throws {
      let rig = try Rig(snapshotRead: { rule, pid in
        Rig.snapshotValue(
          rule: rule, pid: pid,
          evidence: .call(family: .zoom, room: "retained-call"),
          continuity: .ongoing(family: .zoom, room: "retained-call"))
      })
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(
        await settleUntilObserved {
          rig.panel.content.testName == "ask:Zoom" && !rig.coordinator.evidenceReadPendingForTesting
        })
      let original = try #require(rig.coordinator.inputForTesting?.continuity.last)
      #expect(original.owner != nil)
      rig.advance(1)
      let missingAt = rig.clock
      rig.coordinator.deliverWatcherReading([])
      #expect(
        await settleUntilObserved {
          rig.coordinator.inputForTesting?.continuity.last?.id == 2
            && !rig.coordinator.evidenceReadPendingForTesting
        }, "a complete missing-holder frame must not end independent owner queries")
      let frame = try #require(rig.coordinator.inputForTesting)
      #expect(frame.sequence == 2 && frame.takenAt == missingAt)
      #expect(frame.holders.isEmpty)
      #expect(frame.continuity.last?.source == original.source)
      #expect(frame.continuity.last?.owner == original.owner)
      #expect(frame.continuity.last?.value == .ongoing(family: .zoom, room: "retained-call"))
      #expect(rig.starts.isEmpty && rig.stops == 0)
    }

    @Test("Retained browser targets keep established rooms instead of borrowing the latest page")
    func retainedRoomsStayDistinct() async throws {
      let stage = OSAllocatedUnfairLock(initialState: 0)
      let rooms = OSAllocatedUnfairLock(initialState: [String]())
      let rig = try Rig(
        snapshotRead: { rule, pid in
          let index = stage.withLock {
            $0 += 1
            return $0
          }
          let room = index == 1 ? "abc-defg-hij" : "xyz-wxyz-xyz"
          return Rig.snapshotValue(
            rule: rule, pid: pid,
            evidence: .call(family: .googleMeet, room: room),
            continuity: .ongoing(family: .googleMeet, room: room))
        },
        retainedRead: { target in
          rooms.withLock { $0.append(target.room) }
          // A room-A request sees the current room-B page: never relabel its ended proof.
          return .init(
            startEvidence: .call(family: .googleMeet, room: "xyz-wxyz-xyz"),
            continuity: target.room == "abc-defg-hij"
              ? .ended(family: .googleMeet, room: "xyz-wxyz-xyz")
              : .ongoing(family: .googleMeet, room: "xyz-wxyz-xyz"), owner: target.owner)
        })
      rig.reading("com.google.chrome", .active)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(1)
      rig.reading("com.google.chrome", .active)
      #expect(
        await settleUntilObserved {
          stage.withLock { $0 == 2 } && !rig.coordinator.evidenceReadPendingForTesting
        })
      rig.advance(1)
      let at = rig.clock
      rig.coordinator.deliverWatcherReading([])
      #expect(
        await settleUntilObserved {
          rooms.withLock { $0.count == 2 } && !rig.coordinator.evidenceReadPendingForTesting
        })
      let frame = try #require(rig.coordinator.inputForTesting)
      #expect(rooms.withLock { $0 } == ["abc-defg-hij", "xyz-wxyz-xyz"])
      #expect(
        frame.continuity.first { $0.retainedTarget?.room == "abc-defg-hij" }?.value == .unknown)
      #expect(
        frame.continuity.first { $0.retainedTarget?.room == "xyz-wxyz-xyz" }?.value
          == .ongoing(family: .googleMeet, room: "xyz-wxyz-xyz"))
      #expect(frame.holders.isEmpty && frame.takenAt == at && frame.sequence == 3)
      #expect(frame.pendingSources.isEmpty)
      #expect(rig.starts.isEmpty && rig.stops == 0)
    }

    @Test("Missing holders without verified owner attribution never gain a guessed retained read")
    func unverifiedMissingHolderIsNotQueried() async throws {
      let rig = try Rig(snapshotRead: { _, _ in
        .init(startEvidence: .call(family: .zoom, room: "unverified"))
      })
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(
        await settleUntilObserved {
          rig.panel.content.testName == "ask:Zoom" && !rig.coordinator.evidenceReadPendingForTesting
        })
      let before = rig.evidenceReads.withLock { $0 }
      rig.coordinator.deliverWatcherReading([])
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      #expect(rig.coordinator.inputForTesting?.sequence == 2)
      #expect(rig.evidenceReads.withLock { $0 } == before)
      #expect(rig.coordinator.inputForTesting?.pendingSources.isEmpty == true)
    }

    @Test(
      "Off or replacement rejects a late retained result from the actual bounded worker",
      arguments: [true, false])
    func lateRetainedResultIsRejected(off: Bool) async throws {
      let lane = CallEvidenceRead.Lane()
      let gate = DispatchSemaphore(value: 0)
      defer { gate.signal() }
      let entered = OSAllocatedUnfairLock(initialState: false)
      let rig = try Rig(
        snapshotRead: { rule, pid in
          Rig.snapshotValue(
            rule: rule, pid: pid,
            evidence: .call(family: .zoom, room: "retained-old"),
            continuity: .ongoing(family: .zoom, room: "retained-old"))
        },
        retainedRead: { target in
          await CallEvidenceRead.boundedSnapshot(
            rule: target.rule, pid: target.holderPID,
            retained: target, bound: .seconds(10), lane: lane,
            read: { _, _ in
              entered.withLock { $0 = true }
              // deadline-fallback: bounded fixture release, not a latency threshold.
              _ = gate.wait(timeout: .now() + 30)
              return .init(
                startEvidence: .call(family: target.family, room: target.room),
                continuity: .ended(family: target.family, room: target.room), owner: target.owner)
            })
        })
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(
        await settleUntilObserved {
          rig.panel.content.testName == "ask:Zoom" && !rig.coordinator.evidenceReadPendingForTesting
        })
      rig.advance(1)
      rig.coordinator.deliverWatcherReading([])
      #expect(await settleUntilObserved { entered.withLock { $0 } })
      if off {
        rig.settings.meetingCallDetection = "off"
        rig.coordinator.tickForTesting()
      } else {
        rig.coordinator.deliverWatcherReading([
          .init(pid: 900_010, bundleID: "us.zoom.xos", input: .active, object: 2)
        ])
      }
      gate.signal()
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      let frame = try #require(rig.coordinator.inputForTesting)
      #expect(
        !frame.continuity.contains {
          if case .ended = $0.value { return true }
          return false
        })
      #expect(frame.pendingSources.isEmpty)
      #expect(rig.starts.isEmpty && rig.stops == 0)
    }

    @Test("A waiting call cannot reuse expired start proof while a refresh is pending")
    func pendingRefreshDoesNotKeepExpiredStartEligible() async throws {
      let gate = heldReadGate()
      defer {
        gate.continuation.yield(())
        gate.continuation.finish()
      }
      let stage = OSAllocatedUnfairLock(initialState: 0)
      let rig = try Rig(snapshotRead: { rule, pid in
        let index = stage.withLock {
          $0 += 1
          return $0
        }
        if index > 1 { for await _ in gate.stream { break } }
        return Rig.snapshotValue(
          rule: rule, pid: pid,
          evidence: index == 1 ? .call(family: .zoom, room: "waiting") : .unknown,
          continuity: index == 1 ? .ongoing(family: .zoom, room: "waiting") : .unknown)
      })
      rig.dictation = true
      let original = rig.clock
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      #expect(rig.panel.content == nil)
      rig.advance(9)
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { stage.withLock { $0 == 2 } })
      #expect(
        rig.coordinator.inputForTesting?.holders.first?.evidence
          == .call(family: .zoom, room: "waiting"))
      rig.advance(2)
      rig.dictation = false
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content == nil, "the newer microphone frame cannot freshen old start proof")
      let frame = try #require(rig.coordinator.inputForTesting)
      #expect(frame.holders.first?.evidence == nil)
      #expect(frame.takenAt == original.addingTimeInterval(9))
      #expect(frame.continuity.first?.id == 1)
      #expect(frame.continuity.first?.beganAt == original)
      gate.continuation.yield(())
      gate.continuation.finish()
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
    }

    @Test(
      "Microphone polls preserve completed continuity identity and pending refresh is not unknown")
    func continuityIsIndependentOfMicrophoneFrames() async throws {
      let first = heldReadGate()
      let second = heldReadGate()
      defer {
        first.continuation.yield(())
        first.continuation.finish()
        second.continuation.yield(())
        second.continuation.finish()
      }
      let stage = OSAllocatedUnfairLock(initialState: 0)
      let rig = try Rig(snapshotRead: { rule, pid in
        let index = stage.withLock {
          $0 += 1
          return $0
        }
        let stream = index == 1 ? first.stream : second.stream
        for await _ in stream { break }
        return Rig.snapshotValue(
          rule: rule, pid: pid,
          evidence: .call(family: .zoom, room: "same-call"),
          continuity: index == 1 ? .ongoing(family: .zoom, room: "same-call") : .unknown)
      })
      let original = rig.clock
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { stage.withLock { $0 == 1 } })
      rig.advance(1)
      rig.reading("us.zoom.xos", .active)
      first.continuation.yield(())
      first.continuation.finish()
      #expect(
        await settleUntilObserved {
          stage.withLock { $0 == 2 } && rig.coordinator.inputForTesting?.continuity.first?.id == 1
        })
      let pending = try #require(rig.coordinator.inputForTesting)
      #expect(pending.sequence == 2)
      #expect(pending.takenAt == original.addingTimeInterval(1))
      let observed = try #require(pending.continuity.first)
      #expect(observed.beganAt == original)
      #expect(observed.completedAt == original.addingTimeInterval(1))
      #expect(observed.value == .ongoing(family: .zoom, room: "same-call"))
      #expect(pending.pendingSources == [observed.source])
      second.continuation.yield(())
      second.continuation.finish()
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      let finished = try #require(rig.coordinator.inputForTesting)
      #expect(finished.sequence == 2)
      #expect(finished.takenAt == pending.takenAt)
      #expect(finished.continuity.first?.id == 2)
      #expect(finished.continuity.first?.value == .unknown)
      #expect(finished.pendingSources.isEmpty)
    }

    @Test(
      "An activity change withholds stale start proof but still delivers independent continuity")
    func activityChangeDoesNotReadmitOldStart() async throws {
      let gate = heldReadGate()
      defer {
        gate.continuation.yield(())
        gate.continuation.finish()
      }
      let entered = OSAllocatedUnfairLock(initialState: false)
      let rig = try Rig(snapshotRead: { rule, pid in
        entered.withLock { $0 = true }
        for await _ in gate.stream { break }
        return Rig.snapshotValue(
          rule: rule, pid: pid,
          evidence: .call(family: .zoom, room: "same-call"),
          continuity: .ongoing(family: .zoom, room: "same-call"))
      })
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { entered.withLock { $0 } })
      rig.advance(1)
      rig.reading("us.zoom.xos", .inactive)
      gate.continuation.yield(())
      gate.continuation.finish()
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      let frame = try #require(rig.coordinator.inputForTesting)
      #expect(frame.holders.first?.evidence == nil)
      #expect(frame.continuity.first?.value == .ongoing(family: .zoom, room: "same-call"))
      #expect(rig.panel.content == nil)
      #expect(rig.starts.isEmpty)
    }

    @Test("A replacement CoreAudio object cannot receive the old object's late ended result")
    func replacedObjectRejectsLateContinuity() async throws {
      let gate = heldReadGate()
      defer {
        gate.continuation.yield(())
        gate.continuation.finish()
      }
      let stage = OSAllocatedUnfairLock(initialState: 0)
      let rig = try Rig(snapshotRead: { rule, pid in
        let index = stage.withLock {
          $0 += 1
          return $0
        }
        if index == 1 { for await _ in gate.stream { break } }
        return Rig.snapshotValue(
          rule: rule, pid: pid, evidence: .none,
          continuity: index == 1 ? .ended(family: .zoom, room: "old-call") : .unknown)
      })
      rig.coordinator.deliverWatcherReading([
        .init(pid: 900_010, bundleID: "us.zoom.xos", input: .active, object: 1)
      ])
      #expect(await settleUntilObserved { stage.withLock { $0 == 1 } })
      rig.coordinator.deliverWatcherReading([
        .init(pid: 900_010, bundleID: "us.zoom.xos", input: .active, object: 2)
      ])
      gate.continuation.yield(())
      gate.continuation.finish()
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      let frame = try #require(rig.coordinator.inputForTesting)
      #expect(frame.sources.first?.id == 2)
      #expect(frame.continuity.count == 1)
      #expect(frame.continuity.first?.source == frame.sources.first)
      #expect(frame.continuity.first?.value == .unknown)
      #expect(rig.starts.isEmpty && rig.stops == 0)
    }

    @Test(
      "Off and shutdown reject a real worker's late snapshot and settle its task slot",
      arguments: [true, false])
    func lateWorkerCannotReviveStoppedDetection(shutdown: Bool) async throws {
      let lane = CallEvidenceRead.Lane()
      let gate = DispatchSemaphore(value: 0)
      defer { gate.signal() }
      let entered = OSAllocatedUnfairLock(initialState: false)
      let rig = try Rig(snapshotRead: { rule, pid in
        await CallEvidenceRead.boundedSnapshot(
          rule: rule, pid: pid, bound: .seconds(10), lane: lane,
          read: { _, _ in
            entered.withLock { $0 = true }
            // deadline-fallback: release the fixture even if its consumer fails.
            _ = gate.wait(timeout: .now() + 30)
            return Rig.snapshotValue(
              rule: rule, pid: pid,
              evidence: .call(family: .zoom, room: "late"),
              continuity: .ended(family: .zoom, room: "late"))
          })
      })
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { entered.withLock { $0 } })
      if shutdown {
        rig.coordinator.shutDown()
      } else {
        rig.settings.meetingCallDetection = "off"
        rig.coordinator.tickForTesting()
      }
      gate.signal()
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      #expect(rig.coordinator.inputForTesting?.continuity.isEmpty == true)
      #expect(!rig.panel.isShowing)
      #expect(rig.starts.isEmpty && rig.stops == 0)
    }

    @Test("Old lifetime cleanup cannot clear the restarted lifetime's pending read")
    func oldReadCannotClearNewWork() async throws {
      let lane = CallEvidenceRead.Lane()
      let first = DispatchSemaphore(value: 0)
      let second = DispatchSemaphore(value: 0)
      defer {
        first.signal()
        second.signal()
      }
      let stage = OSAllocatedUnfairLock(initialState: 0)
      let rig = try Rig(snapshotRead: { rule, pid in
        await CallEvidenceRead.boundedSnapshot(
          rule: rule, pid: pid, bound: .seconds(10), lane: lane,
          read: { _, _ in
            let index = stage.withLock {
              $0 += 1
              return $0
            }
            // deadline-fallback: hold actual worker completion, even when its caller cancels.
            _ = (index == 1 ? first : second).wait(timeout: .now() + 30)
            return Rig.snapshotValue(
              rule: rule, pid: pid,
              evidence: .call(family: .zoom, room: index == 1 ? "old" : "new"),
              continuity: index == 1
                ? .ended(family: .zoom, room: "old")
                : .ongoing(family: .zoom, room: "new"))
          })
      })
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { stage.withLock { $0 == 1 } })
      rig.settings.meetingCallDetection = "off"
      rig.coordinator.tickForTesting()
      rig.settings.meetingCallDetection = "ask"
      rig.reading("us.zoom.xos", .active)
      first.signal()
      #expect(await settleUntilObserved { stage.withLock { $0 == 2 } })
      #expect(rig.coordinator.evidenceReadPendingForTesting)
      #expect(rig.coordinator.inputForTesting?.continuity.isEmpty == true)
      #expect(rig.coordinator.inputForTesting?.pendingSources.first?.id == 2)
      second.signal()
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      #expect(rig.coordinator.inputForTesting?.continuity.first?.source.id == 2)
      #expect(
        rig.coordinator.inputForTesting?.continuity.first?.value
          == .ongoing(family: .zoom, room: "new"))
    }

    @Test(
      "Completed owner loss or replacement is explicit unknown, not pending or ended",
      arguments: [true, false])
    func ownerLossIsExplicitUnknown(replaced: Bool) async throws {
      let stage = OSAllocatedUnfairLock(initialState: 0)
      let rig = try Rig(snapshotRead: { rule, pid in
        let index = stage.withLock {
          $0 += 1
          return $0
        }
        if index == 1 {
          return Rig.snapshotValue(
            rule: rule, pid: pid,
            evidence: .call(family: .zoom, room: "same-call"),
            continuity: .ongoing(family: .zoom, room: "same-call"))
        }
        if replaced {
          return Rig.snapshotValue(
            rule: rule, pid: pid,
            evidence: .call(family: .zoom, room: "replacement"),
            continuity: .ended(family: .zoom, room: "replacement"), birth: 101)
        }
        return .init(
          startEvidence: .call(family: .zoom, room: "unverified"),
          continuity: .ended(family: .zoom, room: "unverified"))
      })
      rig.reading("us.zoom.xos", .active)
      #expect(
        await settleUntilObserved {
          !rig.coordinator.evidenceReadPendingForTesting
            && rig.coordinator.inputForTesting?.continuity.first?.id == 1
        })
      rig.advance(1)
      rig.reading("us.zoom.xos", .active)
      #expect(
        await settleUntilObserved {
          !rig.coordinator.evidenceReadPendingForTesting
            && rig.coordinator.inputForTesting?.continuity.first?.id == 2
        })
      let frame = try #require(rig.coordinator.inputForTesting)
      #expect(frame.continuity.first?.value == .unknown)
      #expect(frame.continuity.first?.owner == nil)
      #expect(frame.pendingSources.isEmpty)
      #expect(rig.starts.isEmpty && rig.stops == 0)
      if replaced {
        #expect(frame.continuity.first?.source != frame.sources.first)
      } else {
        #expect(frame.holders.first?.evidence == .unknown)
      }
    }

    @Test(
      "A healthy source reaches its consumer before a later source finishes",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/4142"))
    func firstSourceIsNotWithheldByLaterRead() async throws {
      let arrived = AsyncStream<Bool>.makeStream(bufferingPolicy: .bufferingNewest(1))
      let release = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
      defer {
        release.continuation.yield(())
        release.continuation.finish()
        arrived.continuation.finish()
      }
      // deadline-fallback: fail missing reader arrival, never wait forever on a broken fixture.
      DispatchQueue.global().asyncAfter(deadline: .now() + 10) {
        arrived.continuation.yield(false)
        arrived.continuation.finish()
      }
      // deadline-fallback: bound fixture cleanup to half the suite limit; not a latency claim.
      DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
        release.continuation.yield(())
        release.continuation.finish()
      }
      let rig = try Rig(evidenceRead: { rule, _ in
        if case .browser = rule {
          arrived.continuation.yield(true)
          arrived.continuation.finish()
          for await _ in release.stream { break }
          return .none
        }
        return .call(family: .zoom, room: "healthy-first")
      })
      rig.coordinator.deliverWatcherReading([
        .init(pid: 900_010, bundleID: "us.zoom.xos", input: .active),
        .init(pid: 900_011, bundleID: "com.google.chrome", input: .active),
      ])
      var entered = false
      for await value in arrived.stream {
        entered = value
        break
      }
      #expect(entered)
      guard entered else { return }
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(
        await settleUntilObserved { rig.panel.content.testName == "ask:Zoom" },
        "the first completed source must not wait for the later held read")
      release.continuation.yield(())
      release.continuation.finish()
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
    }

    @Test(
      "a tracked call is read again when its microphone becomes inactive",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/4142"))
    func inactiveTrackedSourceGetsFreshEvidence() async throws {
      let rig = try Rig()
      rig.evidenceAnswer.withLock { $0 = .call(family: .zoom, room: "tracked-call") }
      rig.reading("us.zoom.xos", .active)
      // The visible question proves the completed read enrolled this call, not just reader entry.
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(await settleUntilObserved { rig.panel.content.testName == "ask:Zoom" })
      let readsBefore = rig.evidenceReads.withLock { $0 }
      #expect(readsBefore > 0)

      rig.reading("us.zoom.xos", .inactive)

      #expect(await settleUntilObserved { rig.evidenceReads.withLock { $0 } > readsBefore })
      #expect(rig.starts.isEmpty)
      #expect(rig.stops == 0)
    }

    @Test("tracking a call does not enroll unrelated inactive apps for evidence reads")
    func unrelatedInactiveSourceIsNotRead() async throws {
      let rig = try Rig()
      rig.evidenceAnswer.withLock { $0 = .call(family: .zoom, room: "tracked-call") }
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(await settleUntilObserved { rig.panel.content.testName == "ask:Zoom" })
      let readsBefore = rig.evidenceReads.withLock { $0 }

      rig.coordinator.deliverWatcherReading([
        .init(pid: 900_010, bundleID: "us.zoom.xos", input: .inactive),
        .init(pid: 900_011, bundleID: "com.google.chrome", input: .inactive),
      ])

      #expect(rig.coordinator.evidenceReadPendingForTesting)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      #expect(rig.evidenceReads.withLock { $0 } == readsBefore + 1)
      #expect(rig.starts.isEmpty)
      #expect(rig.stops == 0)
    }

    @Test("the live call: one names it; none, two, or an unreadable or ambiguous reading do not")
    func speakerSource() throws {
      let rig = try Rig()
      let sources = rig.coordinator.discovery
      func zoom(_ pid: Int32 = 900_010) -> CallMicrophoneWatcher.Holder {
        .init(pid: pid, bundleID: "us.zoom.xos", input: .active, ownerPID: pid)
      }
      let zoomCall = CallSpeakerSourceAnswer.unique(
        .init(family: .zoom, target: CallSpeakerTarget(pid: 900_010, rule: .callWindow(.zoom))))
      rig.coordinator.deliverWatcherReading([])
      #expect(sources.speakerSource() == .none)
      rig.coordinator.deliverWatcherReading([zoom()])
      #expect(sources.speakerSource() == zoomCall)
      let first = sources.speakerSourceRevision
      rig.coordinator.deliverWatcherReading(
        [zoom()])
      #expect(sources.speakerSourceRevision == first, "the same reading again is no change")
      rig.coordinator.deliverWatcherReading(
        [zoom()], ambiguous: true)
      #expect(sources.speakerSource() == .unavailable)
      #expect(sources.speakerSourceRevision > first)
      let ambiguous = sources.speakerSourceRevision
      rig.coordinator.deliverWatcherReading(
        [zoom()])
      #expect(sources.speakerSourceRevision > ambiguous, "back to the same source is a change")
      rig.coordinator.deliverWatcherReading(
        [zoom(), zoom(900_011)])
      #expect(sources.speakerSource() == .ambiguous, "two app instances")
      rig.coordinator.deliverWatcherReading(
        [
          zoom(),
          .init(pid: 900_020, bundleID: "com.microsoft.teams2", input: .active, ownerPID: 900_020),
        ])
      #expect(sources.speakerSource() == .ambiguous, "two different calls")
      rig.coordinator.deliverWatcherReading(nil)
      #expect(sources.speakerSource() == .unavailable, "an unreadable list")
    }

    @Test("the watcher runs while prompts are on or a recording needs it, and not otherwise")
    func watcherDemand() throws {
      let rig = try Rig()
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.off.rawValue
      rig.coordinator.start()
      defer { rig.coordinator.shutDown() }
      let sources = rig.coordinator.discovery
      #expect(!sources.watching, "prompts off and nothing recording: no watcher")
      sources.beginRecordingDemand()
      #expect(sources.watching == CallMicrophoneWatcher.isSupported, "a recording keeps it on")
      sources.endRecordingDemand()
      #expect(!sources.watching)
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.ask.rawValue
      rig.coordinator.tickForTesting()
      #expect(sources.watching == CallMicrophoneWatcher.isSupported, "prompts on")
      sources.beginRecordingDemand()
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.off.rawValue
      rig.coordinator.tickForTesting()
      #expect(sources.watching == CallMicrophoneWatcher.isSupported, "prompts off mid-recording")
      sources.endRecordingDemand()
      #expect(!sources.watching)
    }

    @Test("with prompts off, a recording's readings never ask about a call")
    func promptsOffNeverAsk() async throws {
      let rig = try Rig()
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.off.rawValue
      rig.coordinator.start()
      defer { rig.coordinator.shutDown() }
      rig.coordinator.discovery.beginRecordingDemand()
      defer { rig.coordinator.discovery.endRecordingDemand() }
      rig.evidenceAnswer.withLock { $0 = .call(family: .zoom, room: "pid-900010") }
      rig.coordinator.deliverWatcherReading(
        [.init(pid: 900_010, bundleID: "us.zoom.xos", input: .active, ownerPID: 900_010)])
      await settleStarts()
      #expect(rig.panel.content == nil)
      #expect(rig.starts.isEmpty)
      #expect(
        rig.coordinator.discovery.speakerSource()
          == .unique(
            .init(family: .zoom, target: CallSpeakerTarget(pid: 900_010, rule: .callWindow(.zoom))))
      )
    }

    @Test("a Zoom call asks; Yes records a Zoom meeting")
    func yesRecords() async throws {
      let rig = try Rig()
      rig.zoomReady()
      #expect(rig.panel.content.testName == "ask:Zoom")
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      #expect(rig.panel.isShowing == false)
      #expect(rig.events.map(\.answer) == [.yes])
    }

    @Test("No records nothing; the first No ever shows the tip once")
    func noShowsTheFirstTip() throws {
      let rig = try Rig()
      rig.zoomReady()
      #expect(rig.press("no"))
      #expect(rig.starts.isEmpty)
      #expect(rig.panel.content == .firstTip)
      #expect(rig.settings.meetingCallFirstTipShown)
      #expect(rig.press("openSettings"))
      #expect(rig.pageShown == 1)
      #expect(
        CallDismissalWindow.counts(
          CallDismissalWindow.decode(rig.settings.meetingCallNoTimestamps), now: rig.clock)
          == ["zoom": 1])
    }

    @Test("an unanswered tip closes by itself after 15 seconds")
    func tipCloses() throws {
      let rig = try Rig()
      rig.zoomReady()
      #expect(rig.press("no"))
      #expect(rig.panel.content == .firstTip)
      rig.advance(14)
      rig.zoom(.active)
      #expect(rig.panel.content == .firstTip)
      rig.advance(1)
      rig.zoom(.active)
      #expect(rig.panel.isShowing == false)
    }

    @Test("the third No for one app shows the last reminder naming it, and nothing turns off")
    func thirdNoShowsTheLastReminder() async throws {
      let rig = try Rig()
      let initialAppsOff = rig.settings.meetingCallAppsOff
      for call in 0..<3 {
        await rig.ongoingZoom()
        #expect(rig.panel.content.testName == "ask:Zoom", "call \(call)")
        #expect(rig.press("no"))
        await rig.endedZoom()
        rig.advance(2)
        await rig.endedZoom()
        rig.advance(CallDetectionPolicy.questionInterval)
      }
      #expect(rig.panel.shown.filter { $0 == .firstTip }.count == 1)
      #expect(rig.panel.content == nil || rig.panel.content == .lastTip(appName: "Zoom"))
      #expect(rig.panel.shown.contains(.lastTip(appName: "Zoom")))
      #expect(rig.settings.meetingCallAppsOff == initialAppsOff)
      #expect(rig.starts.isEmpty)
    }

    @Test("Start by itself records without asking")
    func startByItself() async throws {
      let rig = try Rig()
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.startByItself.rawValue
      rig.zoomReady()
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      #expect(rig.panel.shown.isEmpty)
      #expect(await settleUntilObserved { rig.events.map(\.answer) == [.autoStarted] })
    }

    @Test(
      "a detected meeting counts down, stops, then shows Writing your notes and Your notes are ready"
    )
    func countdownStopsTheDetectedMeeting() async throws {
      let rig = try Rig()
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      let meeting = try #require(rig.recordingID)
      await rig.endedZoom()
      rig.advance(1.6)
      await rig.endedZoom()
      #expect(rig.panel.content.testName == "countdown:10")
      rig.advance(10)
      await rig.endedZoom()
      #expect(
        await settleUntilObserved { rig.stops == 1 && rig.panel.content.testName == "notesWriting" }
      )
      #expect(!rig.press("startNewRecording"), "#4232: no Start a new recording after a call")
      rig.notes[meeting] = .ready
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content == .notesReady(meetingID: meeting))
      let ready = rig.panel.actions
      #expect(rig.press("open"))
      #expect(rig.openedMeetings == [meeting] && !rig.panel.isShowing)
      ready.open()
      #expect(rig.openedMeetings == [meeting], "an old card's Open does nothing")
      rig.coordinator.stepForTesting()
      #expect(!rig.panel.isShowing, "Open ends the follow-up")
    }

    @Test("End recording stops at once and follows the notes")
    func endRecordingStopsNow() async throws {
      let rig = try Rig()
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      await rig.endedZoom()
      rig.advance(1.6)
      await rig.endedZoom()
      #expect(rig.press("endRecording"))
      #expect(
        await settleUntilObserved { rig.stops == 1 && rig.panel.content.testName == "notesWriting" }
      )
    }

    @Test(
      "the notes card's clocks: Writing caps at 120 s, Ready still comes and lasts 60 s, never replayed"
    )
    func notesCardLifetimes() async throws {
      let rig = try Rig()
      let meeting = try await stoppedByCountdown(rig)
      rig.advance(CallDetectionCoordinator.notesWritingCap)
      rig.coordinator.stepForTesting()
      #expect(!rig.panel.isShowing, "Writing hides after its cap")
      rig.notes[meeting] = .ready
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content == .notesReady(meetingID: meeting), "Ready still comes")
      rig.advance(CallDetectionCoordinator.notesReadyLength)
      rig.coordinator.stepForTesting()
      #expect(!rig.panel.isShowing)
      rig.advance(1)
      rig.coordinator.stepForTesting()
      #expect(!rig.panel.isShowing, "an expired Ready never comes back")
    }

    @Test("× hides Writing only; Ready still shows; × on Ready ends the follow-up")
    func notesCardClose() async throws {
      let rig = try Rig()
      let meeting = try await stoppedByCountdown(rig)
      #expect(rig.press("close"))
      rig.coordinator.stepForTesting()
      #expect(!rig.panel.isShowing)
      rig.notes[meeting] = .ready
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content == .notesReady(meetingID: meeting))
      #expect(rig.press("close"))
      rig.coordinator.stepForTesting()
      #expect(!rig.panel.isShowing && rig.openedMeetings.isEmpty)
    }

    @Test(
      "a replaced, failed or deleted meeting ends the notes card, and later readiness cannot revive it"
    )
    func notesCardEnds() async throws {
      let rig = try Rig()
      let meeting = try await stoppedByCountdown(rig)
      rig.notes[meeting] = .ended
      rig.coordinator.stepForTesting()
      #expect(!rig.panel.isShowing)
      rig.notes[meeting] = .ready
      rig.coordinator.stepForTesting()
      #expect(!rig.panel.isShowing, "a retired follow-up never comes back")
      let other = try Rig()
      let second = try await stoppedByCountdown(other)
      // Transcribe again: the meeting's attempt is now another one; the original is never adopted.
      other.attempts[second] = UUID()
      other.notes[second] = .ready
      other.coordinator.stepForTesting()
      #expect(!other.panel.isShowing)
    }

    @Test("a policy card covers the notes card; the notes card comes back with its own clock")
    func notesCardYieldsToQuestions() async throws {
      let rig = try Rig()
      let meeting = try await stoppedByCountdown(rig)
      rig.advance(CallDetectionPolicy.questionInterval)
      rig.zoomReady()
      #expect(rig.panel.content.testName == "ask:Zoom")
      rig.notes[meeting] = .ready
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content.testName == "ask:Zoom", "the question keeps the panel")
      #expect(rig.press("close"))
      #expect(rig.panel.content == .notesReady(meetingID: meeting))
    }

    @Test("a recording with no known attempt gets no notes card")
    func noAttemptNoNotesCard() async throws {
      let rig = try Rig()
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      rig.attempts = [:]
      await rig.endedZoom()
      rig.advance(1.6)
      await rig.endedZoom()
      rig.advance(10)
      await rig.endedZoom()
      #expect(await settleUntilObserved { rig.stops == 1 })
      rig.coordinator.stepForTesting()
      #expect(!rig.panel.isShowing)
    }

    @Test("a Writing button pressed after Ready replaced it does nothing")
    func staleWritingButton() async throws {
      let rig = try Rig()
      let meeting = try await stoppedByCountdown(rig)
      let writing = rig.panel.actions
      rig.notes[meeting] = .ready
      rig.coordinator.stepForTesting()
      writing.dismiss()
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content == .notesReady(meetingID: meeting), "Ready stays")
    }

    @Test("notes finished before the stop returned still show Ready")
    func readyBeforeRegistration() async throws {
      let rig = try Rig()
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      let meeting = try #require(rig.recordingID)
      rig.onStop = { rig.notes[meeting] = .ready }
      await rig.endedZoom()
      rig.advance(1.6)
      await rig.endedZoom()
      #expect(rig.press("endRecording"))
      #expect(await settleUntilObserved { rig.panel.content == .notesReady(meetingID: meeting) })
    }

    @Test("an attempt replaced before the stop returned is never adopted")
    func replacedBeforeRegistration() async throws {
      let rig = try Rig()
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      let meeting = try #require(rig.recordingID)
      rig.onStop = {
        rig.attempts[meeting] = UUID()
        rig.notes[meeting] = .ready
      }
      await rig.endedZoom()
      rig.advance(1.6)
      await rig.endedZoom()
      #expect(rig.press("endRecording"))
      #expect(await settleUntilObserved { rig.stops == 1 })
      rig.coordinator.stepForTesting()
      #expect(!rig.panel.isShowing, "the replacement's notes are not this card's")
    }

    @Test("the panel's own Start keeps its no-card provenance through the call-sound explainer")
    func panelStartThroughExplainer() async throws {
      let rig = try Rig()
      rig.userStartsViaFlow = true
      rig.phase = .recording(meetingID: UUID(), startedAt: rig.clock)
      rig.zoomReady()
      rig.onStop = { rig.zoom(.unknown) }
      #expect(rig.press("yes"))
      #expect(
        await settleUntilObserved {
          rig.stops == 1 && rig.panel.content.testName == "switchNotConfirmed"
        })
      rig.needsExplainer = true
      #expect(rig.press("startNewRecording"))
      #expect(await settleUntilObserved { rig.flowOutcomes == [.waitingForExplainer] })
      rig.needsExplainer = false
      #expect(
        await rig.manualFlow.continueAfterExplainer()
          == .started(.recording(meetingID: rig.manualMeetingID)))
      #expect(!rig.panel.shown.contains { if case .manualStart = $0 { true } else { false } })
    }

    @Test(
      "a cancelled explainer leaves no suppression: a later menu-bar Start still gets its card; History never does"
    )
    func cancelledPanelStartThenMenuStart() async throws {
      let rig = try Rig()
      rig.userStartsViaFlow = true
      rig.phase = .recording(meetingID: UUID(), startedAt: rig.clock)
      rig.zoomReady()
      rig.onStop = { rig.zoom(.unknown) }
      #expect(rig.press("yes"))
      #expect(
        await settleUntilObserved {
          rig.stops == 1 && rig.panel.content.testName == "switchNotConfirmed"
        })
      rig.needsExplainer = true
      #expect(rig.press("startNewRecording"))
      #expect(await settleUntilObserved { rig.flowOutcomes == [.waitingForExplainer] })
      rig.manualFlow.cancelExplainer()
      rig.needsExplainer = false
      #expect(
        await rig.manualFlow.requestStart(from: .history)
          == .started(.recording(meetingID: rig.manualMeetingID)))
      #expect(!rig.panel.shown.contains { if case .manualStart = $0 { true } else { false } })
      rig.phase = .idle
      #expect(
        await rig.manualFlow.requestStart(from: .menu)
          == .started(.recording(meetingID: rig.manualMeetingID)))
      #expect(
        rig.panel.content.testName.hasPrefix("manualStart:"),
        "a genuine menu-bar Start shows its card")
    }

    @Test(
      "the notes decision reads the record: writing, ready only once published, ended otherwise")
    func notesFactFromRecord() {
      let followed = UUID()
      var record = MeetingRecord(engine: .parakeet, trackStatus: [.microphone: .captured])
      record.beginAttempt(
        .init(
          attemptID: followed, requestedEngine: .parakeet, languageIntent: nil,
          requestedEffectiveLanguage: nil))
      func fact(_ r: MeetingRecord?, published: Bool = true) -> MeetingCoordinator.NotesFact {
        MeetingCoordinator.notesFact(record: r, followedAttemptID: followed, published: published)
      }
      for state in [MeetingState.stopping, .queued, .processing] {
        record.state = state
        #expect(fact(record) == .writing, "\(state)")
      }
      record.state = .ready
      record.commitAttempt(
        .init(
          attemptID: followed, requestedEngine: .parakeet, resolvedEngine: .parakeet,
          effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
      #expect(fact(record) == .ready)
      #expect(fact(record, published: false) == .writing, "History publication pending or failed")
      var replaced = record
      replaced.beginAttempt(
        .init(requestedEngine: .parakeet, languageIntent: nil, requestedEffectiveLanguage: nil))
      replaced.state = .queued
      #expect(fact(replaced) == .ended, "Transcribe again replaced the followed attempt")
      var deleting = record
      deleting.deletionRequested = true
      #expect(fact(deleting) == .ended)
      for state in [MeetingState.failed, .notesOnly, .interrupted] {
        var ended = record
        ended.state = state
        #expect(fact(ended) == .ended, "\(state)")
      }
      #expect(fact(nil) == .ended, "deleted")
      var other = record
      other.commitAttempt(
        .init(
          attemptID: UUID(), requestedEngine: .parakeet, resolvedEngine: .parakeet,
          effectiveLanguage: nil, modelIdentity: nil, fallbackReason: nil))
      #expect(fact(other) == .ended, "another attempt committed")
    }

    /// A detected Zoom meeting that the countdown stopped; the panel shows Writing your notes.
    func stoppedByCountdown(_ rig: Rig) async throws -> UUID {
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      let meeting = try #require(rig.recordingID)
      await rig.endedZoom()
      rig.advance(1.6)
      await rig.endedZoom()
      rig.advance(10)
      await rig.endedZoom()
      #expect(
        await settleUntilObserved { rig.stops == 1 && rig.panel.content.testName == "notesWriting" }
      )
      return meeting
    }

    @Test(
      "A completed unknown snapshot cancels a real asynchronous countdown after microphone polls")
    func completedUnknownCancelsCountdown() async throws {
      let rig = try Rig()
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      await rig.endedZoom()
      let firstID = try #require(rig.coordinator.inputForTesting?.continuity.last?.id)
      rig.advance(1)
      rig.coordinator.stepForTesting()
      #expect(rig.coordinator.inputForTesting?.continuity.last?.id == firstID)
      #expect(rig.panel.content.testName != "countdown:10")
      rig.advance(0.6)
      await rig.endedZoom()
      #expect(rig.panel.content.testName == "countdown:10")
      await rig.proof(.unknown, input: .inactive)
      #expect(rig.panel.content == nil)
      rig.advance(10)
      await rig.proof(.unknown, input: .inactive)
      #expect(rig.stops == 0)
    }

    @Test(
      "A real Flow manual fallback on the admitted call gains owned-ID end behavior without another Start",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/4142"))
    func matchingFlowManualFallbackFollowsCallEnd() async throws {
      let rig = try Rig()
      await rig.ongoingZoom()
      #expect(rig.panel.content.testName == "ask:Zoom")
      let result = await rig.manualFlow.requestStart(from: .menu)
      #expect(result == .started(.recording(meetingID: rig.manualMeetingID)))
      rig.coordinator.stepForTesting()
      #expect(
        rig.panel.content.testName == "manualStart:Zoom",
        "the manual fallback records the asked-about call, and its two-second card names it")
      rig.advance(CallDetectionCoordinator.manualStartLength)
      rig.coordinator.stepForTesting()
      #expect(
        rig.panel.content == nil,
        "the start card goes after two seconds; the question does not return")
      #expect(rig.userStarts.count == 1 && rig.starts.isEmpty)
      #expect(rig.events.isEmpty, "manual adoption sends neither duplicate Yes nor autoStarted")
      await rig.endedZoom()
      rig.advance(1.6)
      await rig.endedZoom()
      #expect(rig.panel.content.testName == "countdown:10")
      rig.advance(10)
      await rig.endedZoom()
      #expect(await settleUntilObserved { rig.stops == 1 && rig.phase == .idle })
      #expect(rig.userStarts.count == 1 && rig.starts.isEmpty)
    }

    @Test(
      "a menu-bar Start with no call names the microphone, and the Mac sound only when it is captured",
      arguments: [false, true])
    func menuStartWithoutCall(callSound: Bool) async throws {
      let rig = try Rig()
      rig.callSound = callSound
      #expect(
        await rig.manualFlow.requestStart(from: .menu)
          == .started(.recording(meetingID: rig.manualMeetingID)))
      #expect(rig.panel.content == .manualStart(.microphone(withCallSound: callSound)))
      #expect(!rig.press("close"), "the start card has no buttons")
      rig.advance(CallDetectionCoordinator.manualStartLength)
      rig.coordinator.stepForTesting()
      #expect(!rig.panel.isShowing)
    }

    @Test(
      "the start card goes when its recording stops, and its Mac-sound line follows the capture")
    func startCardFollowsItsRecording() async throws {
      let rig = try Rig()
      rig.callSound = true
      #expect(
        await rig.manualFlow.requestStart(from: .menu)
          == .started(.recording(meetingID: rig.manualMeetingID)))
      #expect(rig.panel.content == .manualStart(.microphone(withCallSound: true)))
      rig.callSound = false
      rig.coordinator.stepForTesting()
      #expect(
        rig.panel.content == .manualStart(.microphone(withCallSound: false)), "call sound failed")
      rig.phase = .idle
      rig.coordinator.stepForTesting()
      #expect(!rig.panel.isShowing, "stopped within two seconds")
    }

    @Test("Open checks the meeting again when pressed: a deleted or replaced one opens nothing")
    func openRechecksTheMeeting() async throws {
      let rig = try Rig()
      let meeting = try await stoppedByCountdown(rig)
      rig.notes[meeting] = .ready
      rig.coordinator.stepForTesting()
      let ready = rig.panel.actions
      rig.notes[meeting] = .ended
      ready.open()
      #expect(rig.openedMeetings.isEmpty)
      #expect(!rig.panel.isShowing)
    }

    @Test("a menu-bar Start with call prompts off still shows the microphone card")
    func menuStartWithPromptsOff() async throws {
      let rig = try Rig()
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.off.rawValue
      #expect(
        await rig.manualFlow.requestStart(from: .menu)
          == .started(.recording(meetingID: rig.manualMeetingID)))
      #expect(rig.panel.content == .manualStart(.microphone(withCallSound: false)))
    }

    @Test("History starts and the panel's own Start recording show no menu-bar card")
    func noStartCardOutsideTheMenuBar() async throws {
      let rig = try Rig()
      #expect(
        await rig.manualFlow.requestStart(from: .history)
          == .started(.recording(meetingID: rig.manualMeetingID)))
      #expect(rig.panel.content == nil)
      let other = try Rig()
      other.userStartsViaFlow = true
      other.phase = .recording(meetingID: UUID(), startedAt: other.clock)
      other.zoomReady()
      other.onStop = { other.zoom(.unknown) }
      #expect(other.press("yes"))
      #expect(
        await settleUntilObserved {
          other.stops == 1 && other.panel.content.testName == "switchNotConfirmed"
        })
      #expect(other.press("startNewRecording"))
      #expect(
        await settleUntilObserved {
          other.phase == .recording(meetingID: other.manualMeetingID, startedAt: other.clock)
        })
      other.coordinator.stepForTesting()
      #expect(other.panel.content.testName != "manualStart:microphone")
      #expect(!other.panel.shown.contains { if case .manualStart = $0 { true } else { false } })
    }

    @Test(
      "A recording visible before Flow returns has no transient question and rejects its old Yes")
    func visibleRecordingBeforeManualSettlement() async throws {
      let rig = try Rig()
      await rig.ongoingZoom()
      let oldYes = rig.panel.actions.yes
      let gate = MeetingCoordinatorTests.Gate()
      defer { gate.open() }
      rig.duringManualStart = {
        rig.coordinator.stepForTesting()
        #expect(rig.panel.content == nil)
        await gate.wait()
      }
      let start = Task { await rig.manualFlow.requestStart(from: .menu) }
      await MeetingCoordinatorTests.eventually(
        "manual recording visible before outcome", drainFiles: false
      ) { gate.parked }
      #expect(rig.phase == .recording(meetingID: rig.manualMeetingID, startedAt: rig.clock))
      oldYes()
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content == nil && rig.starts.isEmpty)
      gate.open()
      #expect(await start.value == .started(.recording(meetingID: rig.manualMeetingID)))
      await rig.endedZoom()
      rig.advance(1.6)
      await rig.endedZoom()
      #expect(rig.panel.content.testName == "countdown:10")
      #expect(rig.userStarts.count == 1 && rig.starts.isEmpty && rig.events.isEmpty)
    }

    @Test("A real history Flow fallback links the already-identified ongoing browser room")
    func browserManualFlowUsesHistoricalRoom() async throws {
      let rig = try Rig()
      let rule = CallAppCatalog.Rule.browser(.chrome)
      let room = "abc-defg-hij"
      await rig.proof(
        .ongoing(family: .googleMeet, room: room), rule: rule, family: .googleMeet, room: room)
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content.testName == "ask:Google Meet")
      #expect(
        await rig.manualFlow.requestStart(from: .history)
          == .started(.recording(meetingID: rig.manualMeetingID)))
      #expect(rig.panel.content == nil)
      await rig.proof(
        .ended(family: .googleMeet, room: room), rule: rule, family: .googleMeet, room: room)
      rig.advance(1.6)
      await rig.proof(
        .ended(family: .googleMeet, room: room), rule: rule, family: .googleMeet, room: room)
      #expect(
        rig.panel.content.testName == "endConfirmation",
        "a page ending asks without stopping the recording")
      #expect(rig.userStarts.count == 1 && rig.starts.isEmpty && rig.events.isEmpty)
    }

    @Test(
      "Read-lifetime invalidation discards a parked manual ticket instead of suppressing later questions forever"
    )
    func invalidatedManualTicketCannotBlockNewLifetime() async throws {
      let rig = try Rig()
      await rig.ongoingZoom()
      let gate = MeetingCoordinatorTests.Gate()
      defer { gate.open() }
      rig.duringManualStart = { await gate.wait() }
      let start = Task { await rig.manualFlow.requestStart(from: .menu) }
      await MeetingCoordinatorTests.eventually(
        "manual ticket parked before invalidation", drainFiles: false
      ) { gate.parked }
      let newer = [
        CallDetectionCoordinator.SimulatedHolder(
          holder: .init(pid: 900_022, bundleID: "com.microsoft.teams2", input: .active),
          evidence: .call(family: .teams, room: "new-lifetime-call"))
      ]
      rig.coordinator.simulate(newer)
      rig.advance(CallDetectionPolicy.questionInterval)
      rig.coordinator.simulate(newer)
      #expect(rig.panel.content.testName == "switchMeeting:Microsoft Teams")
      gate.open()
      await start.value
      #expect(rig.panel.content.testName == "switchMeeting:Microsoft Teams")
      #expect(rig.userStarts.count == 1 && rig.starts.isEmpty)
    }

    /// #4249: a recording linked to Zoom whose app used the microphone after linking, old enough
    /// for a release to count.
    func armedRecording(_ rig: Rig) async throws -> UUID {
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      let meeting = try #require(rig.recordingID)
      rig.advance(CallDetectionPolicy.minRecordingAge)
      await rig.proof(.unknown, input: .active)
      return meeting
    }

    func releaseZoom(_ rig: Rig) async {
      rig.advance(1)
      await rig.proof(.unknown, input: .inactive)
      rig.advance(2)
      await rig.proof(.unknown, input: .inactive)
    }

    func callWords(_ meeting: UUID, endMs: Int) -> MeetingLiveWords.Transcript {
      .init(
        meetingID: meeting,
        lines: [
          .init(
            id: "c-1", track: .callSound, kind: .confirmed, startMs: 0, endMs: endMs, text: "x",
            pieces: MeetingTimedPiece.untimed("x"))
        ],
        tracks: [.callSound: .init(status: .running)])
    }

    @Test(
      "#4249: a hand start's link outcome reaches the meeting at settlement, before any tick",
      arguments: [true, false])
    func handStartFactsReportedAtSettlement(withCall: Bool) async throws {
      let rig = try Rig()
      if withCall { await rig.ongoingZoom() }
      #expect(
        await rig.manualFlow.requestStart(from: .menu)
          == .started(.recording(meetingID: rig.manualMeetingID)))
      let facts = try #require(rig.reportedFacts.last { $0.0 == rig.manualMeetingID }?.1)
      #expect(facts.link == (withCall ? .manual : .noCall))
    }

    @Test("#4249: the countdown's stop carries its reason; Keep reached the meeting before it")
    func stopReasonAndFactsReachTheMeeting() async throws {
      let rig = try Rig()
      let meeting = try await armedRecording(rig)
      await releaseZoom(rig)
      #expect(rig.press("keepRecording"))
      await rig.proof(.unknown, input: .active)
      await releaseZoom(rig)
      rig.advance(CallDetectionPolicy.countdownLength)
      await rig.proof(.unknown, input: .inactive)
      #expect(await settleUntilObserved { rig.stops == 1 })
      #expect(rig.stopReasons == [.callCountdown])
      let last = try #require(rig.reportedFacts.last { $0.0 == meeting }?.1)
      #expect(last.link == .prompt && last.endTrigger == .micRelease && last.keepCount == 1)
    }

    @Test(
      "#4249: Zoom releasing the microphone shows the countdown with Keep; Keep keeps recording")
    func releaseCountdownKeep() async throws {
      let rig = try Rig()
      let meeting = try await armedRecording(rig)
      await releaseZoom(rig)
      #expect(rig.panel.content.testName == "countdown:10")
      #expect(rig.press("keepRecording"))
      #expect(!rig.panel.isShowing)
      rig.advance(CallDetectionPolicy.countdownLength + 2)
      await rig.proof(.unknown, input: .inactive)
      await settleStarts()
      #expect(rig.stops == 0 && rig.recordingID == meeting)
      // The next real release shows a visible countdown again.
      await rig.proof(.unknown, input: .active)
      await releaseZoom(rig)
      #expect(rig.panel.content.testName == "countdown:10")
    }

    @Test(
      "#4249: the call track's advancing live words hold the release countdown; text-only edits do not"
    )
    func callWordsHoldReleaseCountdown() async throws {
      let rig = try Rig()
      let meeting = try await armedRecording(rig)
      rig.transcript = callWords(meeting, endMs: 1_000)
      rig.coordinator.stepForTesting()
      rig.advance(1)
      rig.transcript = callWords(meeting, endMs: 2_000)
      await rig.proof(.unknown, input: .inactive)
      rig.advance(2)
      await rig.proof(.unknown, input: .inactive)
      #expect(!rig.panel.isShowing, "words advanced 2 s ago: held")
      rig.advance(4)
      await rig.proof(.unknown, input: .inactive)
      #expect(rig.panel.content.testName == "countdown:10", "quiet for 6 s: the countdown starts")
      // Same furthest word end, new text: not activity.
      var edited = callWords(meeting, endMs: 2_000)
      edited.lines = [
        .init(
          id: "c-1", track: .callSound, kind: .confirmed, startMs: 0, endMs: 2_000, text: "y",
          pieces: MeetingTimedPiece.untimed("y"))
      ]
      rig.transcript = edited
      rig.advance(1)
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content.testName == "countdown:9", "a text-only edit does not pause it")
    }

    @Test("#4249: a countdown hidden with × stays hidden through a far-side pause and resume")
    func hiddenCountdownSurvivesPause() async throws {
      let rig = try Rig()
      let meeting = try await armedRecording(rig)
      rig.transcript = callWords(meeting, endMs: 1_000)
      rig.coordinator.stepForTesting()
      await releaseZoom(rig)
      #expect(rig.panel.content.testName == "countdown:10")
      #expect(rig.press("close"))
      rig.advance(2)
      rig.transcript = callWords(meeting, endMs: 3_000)
      await rig.proof(.unknown, input: .inactive)
      rig.advance(6)
      await rig.proof(.unknown, input: .inactive)
      rig.coordinator.tickForTesting()
      #expect(!rig.panel.isShowing, "resumed, still hidden")
      rig.advance(9)
      await rig.proof(.unknown, input: .inactive)
      #expect(await settleUntilObserved { rig.stops == 1 }, "the resumed countdown still stops")
    }

    @Test(
      "#4249: the first call words after an empty transcript pause the countdown and keep its time")
    func firstWordsAfterEmptyTranscriptPause() async throws {
      let rig = try Rig()
      let meeting = try await armedRecording(rig)
      rig.transcript = .init(meetingID: meeting, tracks: [.callSound: .init(status: .running)])
      rig.coordinator.stepForTesting()
      await releaseZoom(rig)
      #expect(rig.panel.content.testName == "countdown:10")
      rig.advance(3)
      rig.transcript = callWords(meeting, endMs: 800)
      await rig.proof(.unknown, input: .inactive)
      #expect(!rig.panel.isShowing, "paused by the first words")
      rig.advance(6)
      await rig.proof(.unknown, input: .inactive)
      #expect(rig.panel.content.testName == "countdown:7", "resumed with the 7 s that were left")
    }

    @Test(
      "#4249: a hand-started recording with healthy live words asks after 10 quiet minutes; × only hides it"
    )
    func silenceBackstopThroughCoordinator() async throws {
      let rig = try Rig()
      let meeting = UUID()
      rig.phase = .recording(meetingID: meeting, startedAt: rig.clock)
      rig.attempts[meeting] = UUID()
      rig.transcript = .init(
        meetingID: meeting,
        lines: [
          .init(
            id: "m-1", track: .microphone, kind: .confirmed, startMs: 0, endMs: 500, text: "x",
            pieces: MeetingTimedPiece.untimed("x"))
        ],
        tracks: [.microphone: .init(status: .running)])
      rig.coordinator.stepForTesting()
      for _ in 0..<300 {
        rig.advance(2)
        rig.coordinator.tickForTesting()
      }
      #expect(rig.panel.content.testName == "stillInMeeting:30")
      #expect(rig.press("close"))
      #expect(!rig.panel.isShowing)
      for _ in 0..<15 {
        rig.advance(2)
        rig.coordinator.tickForTesting()
      }
      #expect(await settleUntilObserved { rig.stops == 1 }, "hidden, the 30 s still ran out")
    }

    @Test(
      "#4249: a stopped call-sound track keeps the silence question away while the mic track runs")
    func silenceBackstopNeedsEveryCapturedTrack() async throws {
      let rig = try Rig()
      let meeting = UUID()
      rig.phase = .recording(meetingID: meeting, startedAt: rig.clock)
      rig.transcript = .init(
        meetingID: meeting,
        lines: [
          .init(
            id: "m-1", track: .microphone, kind: .confirmed, startMs: 0, endMs: 500, text: "x",
            pieces: MeetingTimedPiece.untimed("x"))
        ],
        tracks: [
          .microphone: .init(status: .running), .callSound: .init(status: .stopped(.engineFailed)),
        ])
      rig.coordinator.stepForTesting()
      for _ in 0..<310 {
        rig.advance(2)
        rig.coordinator.tickForTesting()
      }
      #expect(!rig.panel.isShowing && rig.stops == 0)
      // A track that is not recorded at all does not count against health.
      rig.transcript?.tracks[.callSound] = .init(status: .off(.notCaptured))
      for _ in 0..<301 {
        rig.advance(2)
        rig.coordinator.tickForTesting()
      }
      #expect(rig.panel.content.testName.hasPrefix("stillInMeeting:"))
    }

    @Test(
      "#4249 Live UAT: a provisional line that keeps growing and an old dropped-audio mark do not stop the question"
    )
    func silenceIgnoresProvisionalAndDropLatch() async throws {
      let rig = try Rig()
      let meeting = UUID()
      rig.phase = .recording(meetingID: meeting, startedAt: rig.clock)
      let confirmed = LiveWordsAssembler.Line(
        id: "m-1", track: .microphone, kind: .confirmed, startMs: 0, endMs: 500, text: "x",
        pieces: MeetingTimedPiece.untimed("x"))
      rig.transcript = .init(
        meetingID: meeting, lines: [confirmed],
        tracks: [.microphone: .init(status: .running, droppedAudio: true)])
      rig.coordinator.stepForTesting()
      for tick in 0..<301 {
        rig.advance(2)
        // A lone provisional "." whose end keeps moving, as Apple speech showed in silence.
        rig.transcript?.lines = [
          confirmed,
          .init(
            id: "p", track: .microphone, kind: .provisional, startMs: 600,
            endMs: 1_000 + tick * 2_000, text: ".", pieces: MeetingTimedPiece.untimed(".")),
        ]
        rig.coordinator.tickForTesting()
      }
      #expect(rig.panel.content.testName.hasPrefix("stillInMeeting:"))
    }

    @Test("#4249: another recording's live words never hold this recording's countdown")
    func otherMeetingWordsIgnored() async throws {
      let rig = try Rig()
      _ = try await armedRecording(rig)
      rig.transcript = callWords(UUID(), endMs: 1_000)
      rig.coordinator.stepForTesting()
      rig.transcript = callWords(UUID(), endMs: 5_000)
      await releaseZoom(rig)
      #expect(rig.panel.content.testName == "countdown:10")
    }

    @Test("× hides the countdown; ticks never redraw it and the recording still stops on time")
    func closeHidesCountdown() async throws {
      let rig = try Rig()
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      await rig.endedZoom()
      rig.advance(1.6)
      await rig.endedZoom()
      #expect(rig.press("close"))
      #expect(!rig.panel.isShowing)
      for _ in 0..<4 {
        rig.advance(2)
        rig.coordinator.tickForTesting()
        #expect(!rig.panel.isShowing, "a hidden countdown stays hidden")
      }
      rig.advance(2)
      await rig.endedZoom()
      #expect(
        await settleUntilObserved { rig.stops == 1 && rig.panel.content.testName == "notesWriting" }
      )
    }

    @Test("a hand-started meeting never stops when a call ends")
    func handStartedMeetingKeepsRecording() async throws {
      let rig = try Rig()
      let original = UUID()
      rig.phase = .recording(meetingID: original, startedAt: rig.clock)
      await rig.ongoingZoom()
      #expect(rig.panel.content.testName == "switchMeeting:Zoom")
      #expect(rig.press("no"))
      await rig.endedZoom()
      rig.advance(2)
      await rig.endedZoom()
      rig.advance(30)
      await rig.endedZoom()
      #expect(rig.stops == 0)
      #expect(rig.starts.isEmpty)
      #expect(
        rig.phase
          == .recording(meetingID: original, startedAt: Date(timeIntervalSince1970: 3_000_000)))
      #expect(rig.panel.content == nil)
      #expect(
        rig.coordinator.inputForTesting?.continuity.contains {
          $0.value == .ended(family: .zoom, room: "owned-call")
        } == true, "actual completed end proof reached policy")
    }

    @Test("a Start that needs a permission or the explainer says so instead of recording")
    func needsAttention() async throws {
      let rig = try Rig()
      rig.nextOutcome = .needsAttention
      rig.zoomReady()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.panel.content == .needsAttention })
      #expect(rig.press("openSettings"))
      #expect(rig.pageShown == 1)
    }

    @Test("Zoom switched off in settings, or setup not finished, never asks")
    func switchedOff() throws {
      let rig = try Rig()
      rig.settings.meetingCallAppsOff = "zoom"
      rig.zoomReady()
      #expect(rig.panel.shown.isEmpty)
      let locked = try Rig()
      locked.settings.meetingOnboardingComplete = false
      locked.zoom(.active)
      #expect(locked.panel.shown.isEmpty)
    }

    @Test("a button the panel does not show is not pressed")
    func pressRefusesHiddenButtons() throws {
      let rig = try Rig()
      #expect(rig.press("yes") == false)
      rig.zoomReady()
      #expect(rig.press("keepRecording") == false)
      #expect(rig.starts.isEmpty)
    }

    @Test("unknown evidence never starts a call, even a calling app with Start by itself")
    func unknownEvidenceNeverStarts() async throws {
      let rig = try Rig()
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.startByItself.rawValue
      rig.reading("com.microsoft.teams2", .active)
      #expect(await settleUntilObserved { rig.evidenceReads.withLock { $0 } >= 1 })
      // Positive control: the same reading with known evidence starts.
      rig.evidenceAnswer.withLock { $0 = .call(family: .teams, room: "pid-900010") }
      rig.reading("com.microsoft.teams2", .active)
      #expect(await settleUntilObserved { rig.starts == [.teams] })
      #expect(rig.starts == [.teams], "the unknown read before it started nothing")
    }

    @Test("a failed microphone read never ends a detected meeting")
    func failedReadNeverStops() async throws {
      let rig = try Rig()
      rig.evidenceAnswer.withLock { $0 = .call(family: .zoom, room: "pid-900010") }
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(await settleUntilObserved { rig.panel.content.testName == "ask:Zoom" })
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      // The microphone reads off once, then every read fails: off is not proven for long.
      rig.reading("us.zoom.xos", .inactive)
      rig.coordinator.deliverWatcherReading(nil)
      rig.advance(30)
      rig.coordinator.deliverWatcherReading(nil)
      rig.advance(30)
      rig.coordinator.deliverWatcherReading(nil)
      #expect(rig.stops == 0)
      #expect(rig.panel.content.testName != "countdown:10")
    }

    @Test("a switch Yes whose held disk read answers low keeps the meeting recording (#4893)")
    func blockedSwitchKeepsRecording() async throws {
      let rig = try Rig()
      let disk = heldReadGate()
      defer {
        disk.continuation.yield(())
        disk.continuation.finish()
      }
      rig.phase = .recording(meetingID: UUID(), startedAt: rig.clock)
      rig.zoomReady()
      #expect(rig.panel.content.testName == "switchMeeting:Zoom")
      rig.capacityRead = { [unowned rig] in
        for await _ in disk.stream { break }
        rig.blocked = true
      }
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.capacityReads == 1 })
      #expect(rig.stops == 0)
      disk.continuation.yield(())
      #expect(await settleUntilObserved { rig.panel.content == .needsAttention })
      #expect(rig.stops == 0)
      #expect(rig.starts.isEmpty)
    }

    @Test("Yes after the app was switched off starts nothing")
    func yesAfterSwitchedOff() async throws {
      let rig = try Rig()
      rig.zoomReady()
      #expect(rig.panel.content.testName == "ask:Zoom")
      rig.settings.meetingCallAppsOff = "zoom"
      _ = rig.press("yes")
      await settleStarts()
      #expect(rig.starts.isEmpty)
      #expect(rig.panel.isShowing == false)
    }

    @Test("a switch question pauses the old meeting's countdown; after No it counts down in view")
    func switchQuestionPausesCountdown() async throws {
      let ended = OSAllocatedUnfairLock(initialState: false)
      let rig = try Rig(snapshotRead: { rule, pid in
        let family: CallAppFamily = rule == .callApp(.teams) ? .teams : .zoom
        let value: CallEvidenceReader.Continuity =
          family == .zoom && ended.withLock({ $0 })
          ? .ended(family: .zoom, room: "owned-call") : .ongoing(family: family, room: "owned-call")
        return Rig.snapshotValue(
          rule: rule, pid: pid,
          evidence: .call(family: family, room: "owned-call"), continuity: value)
      })
      rig.reading("us.zoom.xos", .active)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      rig.advance(CallDetectionPolicy.questionInterval)
      ended.withLock { $0 = true }
      let both: [CallMicrophoneWatcher.Holder] = [
        .init(pid: 900_010, bundleID: "us.zoom.xos", input: .inactive),
        .init(pid: 900_011, bundleID: "com.microsoft.teams2", input: .active),
      ]
      func readBoth() async {
        rig.polledHolders = both
        rig.coordinator.deliverWatcherReading(both)
        #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      }
      await readBoth()
      rig.advance(CallDetectionPolicy.questionReadiness)
      await readBoth()
      #expect(rig.panel.content.testName == "switchMeeting:Microsoft Teams")
      for _ in 0..<7 {
        rig.advance(2)
        await readBoth()
      }
      #expect(rig.stops == 0, "no stop behind the question")
      #expect(rig.panel.content.testName == "switchMeeting:Microsoft Teams")
      #expect(rig.press("no"))
      rig.advance(1)
      await readBoth()
      rig.advance(1.6)
      await readBoth()
      #expect(rig.panel.content.testName == "countdown:10")
      rig.advance(10)
      await readBoth()
      #expect(await settleUntilObserved { rig.stops == 1 })
    }

    @Test("after Off and back, a new call in the same app is asked about again")
    func offStartsFresh() throws {
      let rig = try Rig()
      rig.zoomReady()
      #expect(rig.press("no"))
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.off.rawValue
      rig.zoom(.inactive)
      rig.zoom(.active)
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.ask.rawValue
      rig.panel.hide()
      rig.advance(CallDetectionPolicy.questionInterval)
      rig.zoomReady()
      #expect(rig.panel.content.testName == "ask:Zoom")
    }

    @Test("Yes while the reading is unknown starts nothing and keeps the question")
    func yesWhileUnknownKeepsQuestion() async throws {
      let rig = try Rig()
      rig.zoomReady()
      #expect(rig.panel.content.testName == "ask:Zoom")
      rig.zoom(.unknown)
      #expect(rig.press("yes"))
      await settleStarts()
      #expect(rig.starts.isEmpty)
      #expect(rig.panel.content.testName == "ask:Zoom")
    }

    @Test("with two calls, Yes records the one the panel asked about")
    func yesAnswersTheShownCall() async throws {
      let rig = try Rig()
      let two = {
        rig.coordinator.simulate([
          .init(
            holder: .init(pid: 900_001, bundleID: "us.zoom.xos", input: .active),
            evidence: .call(family: .zoom, room: "pid-900001")),
          .init(
            holder: .init(pid: 900_002, bundleID: "com.microsoft.teams2", input: .active),
            evidence: .call(family: .teams, room: "pid-900002")),
        ])
      }
      two()
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      // Either call may be asked first; Yes records the one on the panel.
      let shown = try #require(rig.panel.content)
      let family: CallAppFamily = shown.testName == "ask:Zoom" ? .zoom : .teams
      #expect(shown.testName == "ask:\(family.displayName)")
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [family] })
    }

    @Test("the panel stays on the screen that holds the menu bar icon")
    func panelOnIconScreen() {
      // A lower-left main display and an upper-right display with the menu bar icon.
      let main = NSRect(x: 0, y: 0, width: 1440, height: 875)
      let upper = NSRect(x: 1440, y: 900, width: 1920, height: 1055)
      let icon = NSRect(x: 3200, y: 1955, width: 24, height: 24)
      let size = NSSize(width: 300, height: 120)
      let origin = CallPromptPanel.origin(
        for: size, anchor: icon, screens: [main, upper], mainScreen: main)
      #expect(upper.contains(origin))
      #expect(upper.contains(NSPoint(x: origin.x + size.width, y: origin.y + size.height)))
    }

    @Test("a refused Start says so on the panel")
    func refusedStartIsShown() async throws {
      let rig = try Rig()
      rig.nextOutcome = .started(.refused(.lowDisk))
      rig.zoomReady()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.panel.content == .couldNotStart })
      #expect(rig.press("openSettings"))
      #expect(rig.pageShown == 1)
    }

    /// #4578: a detected call with no speech engine. When this fails, the user says Yes and
    /// nothing happens, or Open Settings lands somewhere with no way to download an engine.
    @Test("no speech engine: the card says so and Open Settings opens EnviousMeet > Models")
    func noEngineCardOpensModels() async throws {
      let rig = try Rig()
      rig.nextOutcome = .noTranscriptionEngine
      rig.zoomReady()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.panel.content == .noTranscriptionEngine })
      #expect(rig.press("openSettings"))
      #expect(rig.modelsPageShown == 1 && rig.pageShown == 0)
    }

    /// #4578: a hand-started meeting refused for no engine shows the same card.
    @Test("a hand-started meeting with no engine shows the no-engine card")
    func handStartNoEngineCard() async throws {
      let rig = try Rig()
      #expect(rig.coordinator.showNoTranscriptionEngine())
      #expect(await settleUntilObserved { rig.panel.content == .noTranscriptionEngine })
    }

    @Test("a late stop never detaches a newer recording")
    func lateStopKeepsNewerRecording() async throws {
      let rig = try Rig()
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      // The stop returns only after a newer recording started.
      let newer = UUID()
      rig.onStop = { rig.phase = .recording(meetingID: newer, startedAt: rig.clock) }
      await rig.endedZoom()
      rig.advance(1.6)
      await rig.endedZoom()
      rig.advance(10)
      await rig.endedZoom()
      #expect(await settleUntilObserved { rig.stops == 1 })
      #expect(
        rig.panel.content.testName != "notesWriting", "a newer recording gets no old notes card")
    }

    @Test("a slow stop that flushes while the timer ticks still offers a new recording")
    func slowStopKeepsOffer() async throws {
      let rig = try Rig()
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      // Production goes idle before the notes flush; a tick runs during that wait.
      rig.onStop = { rig.coordinator.stepForTesting() }
      await rig.endedZoom()
      rig.advance(1.6)
      await rig.endedZoom()
      rig.advance(10)
      await rig.endedZoom()
      #expect(await settleUntilObserved { rig.panel.content.testName == "notesWriting" })
    }

    @Test("detection switched off during a detected Start is reported as no longer wanted")
    func startNoLongerWanted() async throws {
      let rig = try Rig()
      var wanted: [Bool] = []
      rig.duringStart = {
        wanted.append(await rig.coordinator.detectedStartStillWanted())
        rig.settings.meetingCallAppsOff = "zoom"
        wanted.append(await rig.coordinator.detectedStartStillWanted())
      }
      rig.zoomReady()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { wanted.count == 2 })
      #expect(wanted == [true, false])
    }

    @Test(
      "An automatic Teams guest start reads the same call again before capture",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/4094"))
    func automaticTeamsStartDoesNotUseOldProof() async throws {
      let rig = try Rig()
      defer { rig.coordinator.shutDown() }
      rig.settings.meetingCallDetection = "start_by_itself"
      let rule = CallAppCatalog.Rule.browser(.brave)
      let room = "teams.live.com/light-meetings/launch?p=call"
      var wanted: Bool?
      rig.duringStart = {
        rig.snapshotAnswer.withLock {
          $0 = Rig.snapshotValue(rule: rule, pid: 900_010, evidence: .none)
        }
        wanted = await rig.coordinator.detectedStartStillWanted()
      }

      await rig.proof(.unknown, rule: rule, family: .teams, room: room)
      #expect(await settleUntilObserved { wanted != nil })
      #expect(wanted == false)
    }

    @Test(
      "A fresh Teams guest check shares proof only when both helpers still belong to the same run",
      .bug("https://github.com/saurabhav88/EnviousWispr/issues/4094"), arguments: [false, true])
    func automaticTeamsStartReusesProofForSameBrowserRun(ownerChanged: Bool) async throws {
      let rig = try Rig()
      defer { rig.coordinator.shutDown() }
      rig.settings.meetingCallDetection = "start_by_itself"
      let rule = CallAppCatalog.Rule.browser(.brave)
      let ownerPID: Int32 = 900_100
      rig.snapshotAnswer.withLock {
        $0 = Rig.snapshotValue(
          rule: rule, pid: ownerPID,
          evidence: .call(family: .teams, room: "teams.live.com/light-meetings/launch?p=call"))
      }
      rig.polledHolders = [
        .init(
          pid: 900_010, bundleID: "com.brave.Browser.helper", input: .active, ownerPID: ownerPID),
        .init(
          pid: 900_011, bundleID: "com.brave.Browser.helper", input: .active, ownerPID: ownerPID),
      ]
      var wanted: Bool?
      rig.duringStart = {
        if ownerChanged {
          rig.polledHolders[1] = .init(
            pid: 900_011, bundleID: "com.brave.Browser.helper",
            input: .active, ownerPID: ownerPID + 1)
        }
        wanted = await rig.coordinator.detectedStartStillWanted()
      }
      rig.coordinator.deliverWatcherReading(rig.polledHolders)

      #expect(await settleUntilObserved { wanted != nil })
      #expect(wanted == (ownerChanged == false))
    }

    @Test("an unknown reading during a detected Start keeps it wanted: it is never dropped")
    func unknownDuringStartStaysWanted() async throws {
      let rig = try Rig()
      var wanted: [Bool] = []
      rig.duringStart = {
        await rig.proof(.unknown, input: .unknown)
        wanted.append(await rig.coordinator.detectedStartStillWanted())
      }
      await rig.ongoingZoom()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { wanted.count == 1 })
      #expect(wanted == [true])
      // The Start recorded, so the call's end is watched.
      await rig.endedZoom()
      rig.advance(1.6)
      await rig.endedZoom()
      #expect(rig.panel.content.testName == "countdown:10")
    }

    @Test("Start recording after a failed switch, refused, says so on the panel")
    func refusedNewRecordingIsShown() async throws {
      let rig = try Rig()
      rig.phase = .recording(meetingID: UUID(), startedAt: rig.clock)
      rig.zoomReady()
      rig.onStop = { rig.zoom(.unknown) }
      #expect(rig.press("yes"))
      #expect(
        await settleUntilObserved {
          rig.stops == 1 && rig.panel.content.testName == "switchNotConfirmed"
        })
      rig.nextOutcome = .started(.refused(.lowDisk))
      #expect(rig.press("startNewRecording"))
      #expect(await settleUntilObserved { rig.panel.content == .couldNotStart })
    }

    @Test("two browser processes showing one meeting are one call")
    func oneBrowserMeetingIsOneCall() async throws {
      let rig = try Rig()
      let meet = CallEvidenceReader.Evidence.call(family: .googleMeet, room: "abc-defg-hij")
      let both: (CallMicrophoneWatcher.Input) -> Void = { second in
        rig.coordinator.simulate([
          .init(
            holder: .init(pid: 900_031, bundleID: "com.google.chrome", input: .active),
            evidence: meet),
          .init(
            holder: .init(pid: 900_032, bundleID: "com.google.chrome.helper", input: second),
            evidence: meet),
        ])
      }
      both(.inactive)
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content.testName == "ask:Google Meet")
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.googleMeet] })
      both(.active)
      #expect(rig.panel.content.testName != "switchMeeting:Google Meet")
      #expect(rig.panel.shown.filter { $0.testName == "switchMeeting:Google Meet" }.isEmpty)
    }

    @Test("the notes card goes away for good when a new recording starts elsewhere")
    func stoppedOfferEndsOnNewRecording() async throws {
      let rig = try Rig()
      _ = try await stoppedByCountdown(rig)
      rig.phase = .recording(meetingID: UUID(), startedAt: rig.clock)
      await rig.endedZoom()
      #expect(rig.panel.isShowing == false)
      rig.phase = .idle
      rig.coordinator.stepForTesting()
      #expect(rig.panel.isShowing == false, "the retired follow-up never comes back")
    }

    @Test("another tab or an unknown microphone never stops a browser meeting's recording")
    func browserMeetingSurvivesTabsAndUnknown() async throws {
      let rig = try Rig()
      let meet = CallEvidenceReader.Evidence.call(family: .googleMeet, room: "abc-defg-hij")
      let chrome: (CallMicrophoneWatcher.Input, CallEvidenceReader.Evidence) -> Void = {
        input, evidence in
        rig.coordinator.simulate([
          .init(
            holder: .init(pid: 900_041, bundleID: "com.google.chrome", input: input),
            evidence: evidence)
        ])
      }
      chrome(.active, meet)
      rig.advance(CallDetectionPolicy.questionReadiness)
      chrome(.active, meet)
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.googleMeet] })
      // Another tab for 12 seconds while the call goes on.
      for second in 0..<12 {
        rig.advance(1)
        chrome(.active, .none)
        #expect(rig.panel.content.testName != "countdown:10", "second \(second)")
      }
      // The microphone reading goes unknown for 30 seconds.
      for _ in 0..<30 {
        rig.advance(1)
        chrome(.unknown, .none)
      }
      #expect(rig.stops == 0)
      // Losing input still supplies no independent end proof.
      chrome(.inactive, .none)
      rig.advance(1.6)
      chrome(.inactive, .none)
      #expect(rig.panel.content.testName != "countdown:10")
      #expect(rig.stops == 0)
    }

    @Test("another meeting's page asks to switch and never stops the meeting being recorded")
    func otherMeetingPageKeepsRecording() async throws {
      let rig = try Rig()
      let roomA = CallEvidenceReader.Evidence.call(family: .googleMeet, room: "aaa-aaaa-aaa")
      let roomB = CallEvidenceReader.Evidence.call(family: .googleMeet, room: "bbb-bbbb-bbb")
      let chrome: (CallEvidenceReader.Evidence) -> Void = { evidence in
        rig.coordinator.simulate([
          .init(
            holder: .init(pid: 900_051, bundleID: "com.google.chrome", input: .active),
            evidence: evidence)
        ])
      }
      chrome(roomA)
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.googleMeet] })
      rig.advance(CallDetectionPolicy.questionInterval)
      chrome(roomB)
      rig.advance(CallDetectionPolicy.questionReadiness)
      chrome(roomB)
      #expect(rig.panel.content.testName == "switchMeeting:Google Meet")
      #expect(rig.press("no"))
      for _ in 0..<20 {
        rig.advance(1)
        chrome(roomB)
      }
      #expect(rig.stops == 0)
      #expect(rig.panel.content.testName != "countdown:10")
    }

    @Test("Chrome losing its microphone with an unreadable page never independently ends a meeting")
    func offMicrophoneEndsBrowserMeeting() async throws {
      let rig = try Rig()
      let meet = CallEvidenceReader.Evidence.call(family: .googleMeet, room: "abc-defg-hij")
      let chrome: (CallMicrophoneWatcher.Input, CallEvidenceReader.Evidence) -> Void = {
        input, evidence in
        rig.coordinator.simulate([
          .init(
            holder: .init(pid: 900_061, bundleID: "com.google.chrome", input: input),
            evidence: evidence)
        ])
      }
      chrome(.active, meet)
      rig.advance(CallDetectionPolicy.questionReadiness)
      chrome(.active, meet)
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.googleMeet] })
      chrome(.inactive, .unknown)
      rig.advance(20)
      chrome(.inactive, .unknown)
      #expect(rig.panel.content.testName != "countdown:10")
      #expect(rig.stops == 0)
    }

    @Test("Browser end consent keeps recording until explicit Stop, even while AX is parked")
    func browserStopDoesNotWaitForAX() async throws {
      let lane = CallEvidenceRead.Lane()
      let slow = DispatchSemaphore(value: 0)
      defer { slow.signal() }
      let state = OSAllocatedUnfairLock(
        initialState: (
          value: CallEvidenceReader.Continuity.ongoing(family: .googleMeet, room: "abc-defg-hij"),
          park: false, entered: false
        ))
      let rig = try Rig(snapshotRead: { rule, pid in
        await CallEvidenceRead.boundedSnapshot(
          rule: rule, pid: pid, bound: .seconds(10), lane: lane,
          read: { rule, pid in
            let captured = state.withLock { state in
              if state.park { state.entered = true }
              return (state.value, state.park)
            }
            if captured.1 {
              // deadline-fallback: fixture cleanup, never a timing assertion.
              _ = slow.wait(timeout: .now() + 30)
            }
            return Rig.snapshotValue(
              rule: rule, pid: pid,
              evidence: .call(family: .googleMeet, room: "abc-defg-hij"), continuity: captured.0)
          })
      })
      defer { rig.coordinator.shutDown() }
      rig.coordinator.enablePollingForTesting()
      rig.reading("com.google.Chrome", .active)
      #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(rig.press("yes"))
      #expect(
        await settleUntilObserved {
          rig.starts == [.googleMeet] && !rig.coordinator.refreshPendingForTesting
        })
      state.withLock { $0.value = .ended(family: .googleMeet, room: "abc-defg-hij") }
      for _ in 0..<2 {
        rig.advance(2)
        rig.reading("com.google.Chrome", .inactive)
        #expect(await settleUntilObserved { !rig.coordinator.evidenceReadPendingForTesting })
      }
      #expect(rig.panel.content.testName == "endConfirmation")
      let answers = rig.events
      rig.advance(CallDetectionPolicy.promptTimeout + CallDetectionPolicy.countdownLength)
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content.testName == "endConfirmation" && rig.stops == 0)
      state.withLock { $0.park = true }
      rig.reading("com.google.Chrome", .inactive)
      #expect(await settleUntilObserved { state.withLock { $0.entered } })
      #expect(!rig.press("yes"), "Start Yes is not an end-consent button")
      #expect(rig.press("stopRecording"))
      #expect(
        await settleUntilObserved { rig.stops == 1 },
        "explicit Stop must precede parked AX completion")
      #expect(rig.events == answers)
      #expect(
        lane.reading.withLock { $0 },
        "Stop was emitted while the physical worker was still occupied")
      #expect(await releaseWorker(lane, gate: slow))
      #expect(!lane.reading.withLock { $0 })
      #expect(await settleUntilObserved { rig.panel.content.testName == "notesWriting" })
      #expect(!rig.press("stopRecording"))
    }

    @Test("fresh ongoing browser-call proof withdraws browser end consent")
    func microphoneBackOnOtherTabCancelsCountdown() async throws {
      let rig = try Rig()
      let rule = CallAppCatalog.Rule.browser(.chrome)
      let room = "abc-defg-hij"
      await rig.proof(
        .ongoing(family: .googleMeet, room: room), rule: rule, family: .googleMeet, room: room)
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.googleMeet] })
      await rig.proof(
        .ended(family: .googleMeet, room: room), input: .inactive,
        rule: rule, family: .googleMeet, room: room)
      rig.advance(1.6)
      await rig.proof(
        .ended(family: .googleMeet, room: room), input: .inactive,
        rule: rule, family: .googleMeet, room: room)
      #expect(rig.panel.content.testName == "endConfirmation")
      rig.advance(2)
      await rig.proof(
        .ongoing(family: .googleMeet, room: room),
        rule: rule, family: .googleMeet, room: room)
      #expect(rig.panel.isShowing == false)
      rig.advance(30)
      await rig.proof(
        .ongoing(family: .googleMeet, room: room),
        rule: rule, family: .googleMeet, room: room)
      #expect(rig.stops == 0)
    }

    @Test("Slack's app and helper holding the microphone for one huddle are one call")
    func nativeHelperIsSameCall() async throws {
      let rig = try Rig()
      let huddle = { (pid: Int32) in
        CallEvidenceReader.Evidence.call(family: .slack, room: "pid-900080")
      }
      rig.coordinator.simulate([
        .init(
          holder: .init(pid: 900_080, bundleID: "com.tinyspeck.slackmacgap", input: .active),
          evidence: huddle(900_080))
      ])
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(rig.panel.content.testName == "ask:Slack")
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.slack] })
      rig.coordinator.simulate([
        .init(
          holder: .init(pid: 900_080, bundleID: "com.tinyspeck.slackmacgap", input: .active),
          evidence: huddle(900_080)),
        .init(
          holder: .init(pid: 900_081, bundleID: "com.tinyspeck.slackmacgap.helper", input: .active),
          evidence: huddle(900_081)),
      ])
      #expect(rig.panel.shown.filter { $0.testName == "switchMeeting:Slack" }.isEmpty)
    }

    @Test("a browser handing its microphone to a new process on another tab keeps recording")
    func browserHandoverKeepsRecording() async throws {
      let rig = try Rig()
      let meet = CallEvidenceReader.Evidence.call(family: .googleMeet, room: "abc-defg-hij")
      rig.coordinator.simulate([
        .init(
          holder: .init(pid: 900_091, bundleID: "com.google.chrome", input: .active), evidence: meet
        )
      ])
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.googleMeet] })
      for _ in 0..<30 {
        rig.advance(1)
        rig.coordinator.simulate([
          .init(
            holder: .init(pid: 900_092, bundleID: "com.google.chrome.helper", input: .active),
            evidence: .none)
        ])
      }
      #expect(rig.stops == 0)
      #expect(rig.panel.content.testName != "countdown:10")
    }

    @Test("Yes after a recording started from the menu asks to switch instead")
    func yesAfterManualStartAsksToSwitch() async throws {
      let rig = try Rig()
      rig.zoomReady()
      #expect(rig.panel.content.testName == "ask:Zoom")
      rig.phase = .recording(meetingID: UUID(), startedAt: rig.clock)
      #expect(rig.press("yes"))
      await settleStarts()
      #expect(rig.panel.content.testName == "switchMeeting:Zoom")
      #expect(rig.starts.isEmpty)
    }

    @Test("the last reminder for a browser meeting names Meetings in a browser")
    func browserLastTipNamesTheSwitch() throws {
      let rig = try Rig()
      rig.settings.meetingCallFirstTipShown = true
      let t = Int64(rig.clock.timeIntervalSince1970)
      rig.settings.meetingCallNoTimestamps = "browser=\(t - 100)|\(t - 50)"
      rig.coordinator.simulate([
        .init(
          holder: .init(pid: 900_101, bundleID: "com.google.chrome", input: .active),
          evidence: .call(family: .googleMeet, room: "abc-defg-hij"))
      ])
      rig.advance(CallDetectionPolicy.questionReadiness)
      rig.coordinator.stepForTesting()
      #expect(
        rig.panel.content
          == .ask(
            .web(.googleMeet, browserBundleID: "com.google.chrome"),
            disableAppName: "Meetings in a browser"))
      #expect(rig.press("no"))
      #expect(rig.panel.content == .lastTip(appName: "Meetings in a browser"))
      #expect(
        CallDismissalWindow.counts(
          CallDismissalWindow.decode(rig.settings.meetingCallNoTimestamps), now: rig.clock)
          == ["browser": 3])
      #expect(rig.press("disableApp"))
      #expect(CallAppCatalog.appsOff(from: rig.settings.meetingCallAppsOff).contains("browser"))
      #expect(rig.settings.meetingCallNoTimestamps.isEmpty)
      #expect(rig.panel.content == nil)
    }

    @Test("Ask card exposes disableApp after 2 dismissals in 14 days and mutes on press")
    func askCardMuteAfterTwoDismissals() throws {
      let rig = try Rig()
      rig.settings.meetingCallFirstTipShown = true
      let t = Int64(rig.clock.timeIntervalSince1970)
      rig.settings.meetingCallNoTimestamps = "zoom=\(t - 120)|\(t - 60)"
      rig.zoomReady()
      guard case .ask(_, let disableName) = rig.panel.content else {
        Issue.record("expected ask panel")
        return
      }
      #expect(disableName == "Zoom")
      #expect(rig.press("disableApp"))
      #expect(CallAppCatalog.appsOff(from: rig.settings.meetingCallAppsOff).contains("zoom"))
      #expect(rig.settings.meetingCallNoTimestamps.isEmpty)
      #expect(rig.panel.content == nil)
      #expect(rig.events.map(\.answer) == [.no])
    }

    @Test("re-enabling a call-app switch via SettingsManager clears its rolling dismissal history")
    func setCallAppEnabledClearsDismissalHistory() throws {
      let rig = try Rig()
      let switchID = CallAppCatalog.customSwitchID(for: "com.example.ktalk")
      let t = Int64(rig.clock.timeIntervalSince1970)
      rig.settings.meetingCallNoTimestamps = "\(switchID)=\(t - 120)|\(t - 60)"
      rig.settings.setCallAppEnabled(switchID, enabled: false)
      #expect(CallAppCatalog.appsOff(from: rig.settings.meetingCallAppsOff).contains(switchID))
      #expect(
        !rig.settings.meetingCallNoTimestamps.isEmpty,
        "manual off leaves history until re-enabled")

      rig.settings.setCallAppEnabled(switchID, enabled: true)
      #expect(!CallAppCatalog.appsOff(from: rig.settings.meetingCallAppsOff).contains(switchID))
      #expect(rig.settings.meetingCallNoTimestamps.isEmpty)

      rig.settings.meetingCallNoTimestamps = "\(switchID)=\(t - 30)"
      rig.settings.setCallAppEnabled(switchID, enabled: false, clearDismissals: true)
      #expect(CallAppCatalog.appsOff(from: rig.settings.meetingCallAppsOff).contains(switchID))
      #expect(rig.settings.meetingCallNoTimestamps.isEmpty)
    }

    @Test("a switch whose new call goes unknown after the stop says so and offers a Start")
    func switchThatCannotConfirmSaysSo() async throws {
      let rig = try Rig()
      rig.phase = .recording(meetingID: UUID(), startedAt: rig.clock)
      rig.zoomReady()
      #expect(rig.panel.content.testName == "switchMeeting:Zoom")
      rig.onStop = { rig.zoom(.unknown) }
      #expect(rig.press("yes"))
      #expect(
        await settleUntilObserved {
          rig.stops == 1 && rig.panel.content.testName == "switchNotConfirmed"
        })
      #expect(rig.starts.isEmpty)
      #expect(rig.press("startNewRecording"))
      #expect(await settleUntilObserved { rig.userStarts == [.zoom] })
    }

    @Test("a withdrawn Start asks again only after a fresh microphone opportunity")
    func withdrawnStartAsksAgain() async throws {
      let rig = try Rig()
      rig.nextOutcome = .started(.superseded(meetingID: nil))
      rig.zoomReady()
      #expect(rig.press("yes"))
      #expect(await settleUntilObserved { rig.starts == [.zoom] })
      rig.nextOutcome = nil
      rig.panel.hide()
      rig.advance(CallDetectionPolicy.questionInterval)
      rig.zoomReady()
      #expect(rig.panel.content == nil, "unchanged input cannot replay the superseded Ask")
      rig.zoom(.inactive)
      rig.zoomReady()
      #expect(rig.panel.content.testName == "ask:Zoom")
    }

    @Test("a switch question becomes Record this call? once the recording stops from the menu")
    func menuStopTurnsSwitchIntoAsk() throws {
      let rig = try Rig()
      rig.phase = .recording(meetingID: UUID(), startedAt: rig.clock)
      rig.zoomReady()
      #expect(rig.panel.content.testName == "switchMeeting:Zoom")
      rig.phase = .idle
      rig.zoom(.active)
      #expect(rig.panel.content.testName == "ask:Zoom")
    }

    @Test("Start by itself sends no started event when the Start needs attention")
    func autoStartedOnlyWhenRecording() async throws {
      let rig = try Rig()
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.startByItself.rawValue
      rig.nextOutcome = .needsAttention
      rig.zoomReady()
      #expect(await settleUntilObserved { rig.panel.content == .needsAttention })
      #expect(!rig.events.map(\.answer).contains(.autoStarted))
    }

    @Test("#5034: idle startup with detection off or enabled leaves presentation clock parked")
    func offIdleLeavesClockParked() throws {
      let rig = try Rig()
      rig.wireSettingsCallbacks()
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.off.rawValue
      rig.coordinator.start()
      defer { rig.coordinator.shutDown() }
      #expect(!rig.coordinator.isClockRunningForTesting)

      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.ask.rawValue
      #expect(!rig.coordinator.isClockRunningForTesting)

      rig.settings.meetingOnboardingComplete = false
      #expect(!rig.coordinator.isClockRunningForTesting)
    }

    @Test("#5034: Off-mode timed cards arm clock from parked state and clear on next tick")
    func offModeTimedCardsDriveAndParkClock() async throws {
      let rig = try Rig()
      rig.wireSettingsCallbacks()
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.off.rawValue
      rig.coordinator.start()
      defer { rig.coordinator.shutDown() }
      #expect(!rig.coordinator.isClockRunningForTesting)

      #expect(rig.coordinator.showNoTranscriptionEngine())
      #expect(rig.panel.content == .noTranscriptionEngine)
      #expect(rig.coordinator.isClockRunningForTesting)
      rig.coordinator.fireClockForTesting()
      #expect(rig.panel.content == nil)
      #expect(!rig.coordinator.isClockRunningForTesting)

      let rec1 = UUID()
      let req1 = CallDetectionPolicy.AcceptedStart(
        generation: 1, route: .menu, acceptedAt: rig.clock, fromCallPanel: false)
      rig.coordinator.acceptedStart(req1)
      rig.phase = .recording(meetingID: rec1, startedAt: rig.clock)
      rig.coordinator.settledStart(req1, recordingID: rec1)
      #expect(rig.coordinator.isClockRunningForTesting)
      rig.advance(CallDetectionCoordinator.manualStartLength)
      rig.coordinator.fireClockForTesting()
      #expect(!rig.coordinator.isClockRunningForTesting)

      // Off-mode Stop after manualCard expired schedules one idle cleanup pass and re-parks.
      rig.phase = .idle
      #expect(rig.coordinator.isClockRunningForTesting)
      rig.coordinator.fireClockForTesting()
      #expect(!rig.coordinator.isClockRunningForTesting)
    }

    @Test(
      "#5034: unlinked recording, wake holdoff, switch expiry, nested settings, stale timer, and command logging"
    )
    func phaseWakeSwitchCoalescingAndLogging() async throws {
      let rig = try Rig()
      rig.wireSettingsCallbacks()
      rig.coordinator.start()
      defer { rig.coordinator.shutDown() }

      // Unlinked recording keeps clock armed when enabled and parks after return to idle.
      let id = UUID()
      rig.phase = .recording(meetingID: id, startedAt: rig.clock)
      #expect(rig.coordinator.isClockRunningForTesting)
      rig.phase = .idle
      #expect(rig.coordinator.isClockRunningForTesting)
      rig.coordinator.fireClockForTesting()
      #expect(!rig.coordinator.isClockRunningForTesting)

      // Off-mode wake holdoff arms for 10 s and parks cleanly at boundary.
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.off.rawValue
      rig.coordinator.wakeForTesting()
      #expect(rig.coordinator.isClockRunningForTesting)
      rig.advance(CallDetectionPolicy.wakeHoldoff)
      rig.coordinator.fireClockForTesting()
      #expect(!rig.coordinator.isClockRunningForTesting)

      // Nested .markFirstTipShown settings write coalesces without losing state, and ending the
      // call after noteTimeout parks the clock.
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.ask.rawValue
      await rig.ongoingZoom()
      #expect(rig.press("no"))
      #expect(rig.panel.content == .firstTip)
      #expect(rig.settings.meetingCallFirstTipShown)
      rig.advance(CallDetectionPolicy.noteTimeout)
      rig.coordinator.fireClockForTesting()
      #expect(rig.panel.content == nil)
      await rig.endedZoom()
      rig.advance(CallDetectionPolicy.endConfirm + 0.5)
      await rig.endedZoom()
      rig.coordinator.fireClockForTesting()
      #expect(!rig.coordinator.isClockRunningForTesting)

      // Failed-switch offer expires at stoppedOffer and clock parks once the offered call ends.
      let rigSwitch = try Rig()
      rigSwitch.wireSettingsCallbacks()
      rigSwitch.coordinator.start()
      defer { rigSwitch.coordinator.shutDown() }
      rigSwitch.phase = .recording(meetingID: UUID(), startedAt: rigSwitch.clock)
      await rigSwitch.ongoingZoom()
      rigSwitch.onStop = {
        rigSwitch.snapshotAnswer.withLock {
          $0 = Rig.snapshotValue(rule: .callWindow(.zoom), pid: 900_010, evidence: .unknown)
        }
        rigSwitch.polledHolders = []
      }
      #expect(rigSwitch.press("yes"))
      #expect(
        await settleUntilObserved { rigSwitch.panel.content.testName == "switchNotConfirmed" })
      #expect(rigSwitch.stops == 1)
      rigSwitch.advance(CallDetectionPolicy.stoppedOffer)
      rigSwitch.coordinator.fireClockForTesting()
      #expect(rigSwitch.panel.content == nil)
      await rigSwitch.endedZoom()
      rigSwitch.advance(CallDetectionPolicy.endConfirm + 0.5)
      await rigSwitch.endedZoom()
      rigSwitch.coordinator.fireClockForTesting()
      #expect(!rigSwitch.coordinator.isClockRunningForTesting)

      // Stale clock callback after shutDown does nothing.
      rigSwitch.coordinator.shutDown()
      rigSwitch.coordinator.fireClockForTesting(stale: true)
      #expect(!rigSwitch.coordinator.isClockRunningForTesting)
    }

    @Test(
      "#5034: long transcript call-words tracking and unchanged-key command logging work cleanly")
    func callWordsSinglePassAndCommandLogOnUnchangedState() async throws {
      let rig = try Rig()
      let id = UUID()
      rig.phase = .recording(meetingID: id, startedAt: rig.clock)
      var transcript = callWords(id, endMs: 100)
      transcript.lines = (0..<50).map { i in
        .init(
          id: "c-\(i)", track: .callSound, kind: .confirmed, startMs: i * 100,
          endMs: (i + 1) * 100, text: "w", pieces: MeetingTimedPiece.untimed("w"))
      }
      transcript.tracks[.microphone] = .init(status: .running)
      rig.transcript = transcript
      rig.coordinator.stepForTesting()
      rig.advance(1)
      rig.transcript?.lines.append(
        .init(
          id: "c-50", track: .callSound, kind: .confirmed, startMs: 5000, endMs: 5500,
          text: "new", pieces: MeetingTimedPiece.untimed("new")))
      rig.coordinator.stepForTesting()

      // Command emission logs without a state line when diagnosticKey is unchanged, and still logs
      // alongside real async start commands.
      let rig2 = try Rig()
      var loggedBatches: [[String]] = []
      rig2.coordinator.onDecisionLogForTesting = { loggedBatches.append($0) }
      rig2.zoomReady()
      #expect(loggedBatches.last?.count == 1 && loggedBatches.last?[0].hasPrefix("state ") == true)
      let batchCountBeforeCommand = loggedBatches.count
      rig2.coordinator.logCommandOnCurrentStateForTesting(.start(operation: 99, family: .zoom))
      #expect(loggedBatches.count == batchCountBeforeCommand + 1)
      #expect(loggedBatches.last == ["command start app=zoom"])

      #expect(rig2.press("yes"))
      #expect(await settleUntilObserved { rig2.starts == [.zoom] })
      #expect(loggedBatches.contains { $0.contains("command start app=zoom") })
    }

    @Test(
      "switch Yes runs off-main mic check without stopping on unavailable, bypasses stale mic cache, and binds grant per operation"
    )
    func switchOffMainMicCheckAndOperationGrant() async throws {
      // 1. Press mic check returning .unavailable keeps existing recording running even if optimistic cache says unblocked.
      let unavailableRig = try Rig()
      unavailableRig.phase = .recording(meetingID: UUID(), startedAt: unavailableRig.clock)
      unavailableRig.blocked = false
      unavailableRig.nonMicSwitchBlocked = false
      unavailableRig.switchMicCheck = { .unavailable }
      unavailableRig.zoomReady()
      #expect(unavailableRig.panel.content.testName == "switchMeeting:Zoom")
      #expect(unavailableRig.press("yes"))
      #expect(await settleUntilObserved { unavailableRig.panel.content == .needsAttention })
      #expect(unavailableRig.switchMicChecks == 1)
      #expect(unavailableRig.stops == 0)
      #expect(unavailableRig.confirmedStarts.isEmpty)
      #expect(unavailableRig.phase != .idle)

      // 2. Valid .authorized press grant is NOT vetoed by stale negative mic cache (`blocked = true`) and triggers zero post-Stop mic reads.
      let validRig = try Rig()
      validRig.phase = .recording(meetingID: UUID(), startedAt: validRig.clock)
      validRig.blocked = true
      validRig.nonMicSwitchBlocked = false
      validRig.switchMicCheck = { .value(.authorized) }
      validRig.zoomReady()
      #expect(validRig.panel.content.testName == "switchMeeting:Zoom")
      #expect(validRig.press("yes"))
      #expect(
        await settleUntilObserved {
          validRig.stops == 1 && validRig.confirmedStarts.count == 1
        })
      #expect(validRig.switchMicChecks == 1)
      #expect(validRig.confirmedStarts.first?.0 == .zoom)
      #expect(validRig.confirmedStarts.first?.1 == .value(.authorized))

      // 3. Abandoned switch (target lost during Stop) clears its grant at .stopFinished so a later Start never consumes it.
      let abandonedRig = try Rig()
      abandonedRig.phase = .recording(meetingID: UUID(), startedAt: abandonedRig.clock)
      abandonedRig.nonMicSwitchBlocked = false
      abandonedRig.switchMicCheck = { .value(.authorized) }
      abandonedRig.zoomReady()
      abandonedRig.onStop = { abandonedRig.zoom(.unknown) }
      #expect(abandonedRig.press("yes"))
      #expect(
        await settleUntilObserved {
          abandonedRig.stops == 1 && abandonedRig.panel.content.testName == "switchNotConfirmed"
        })
      #expect(abandonedRig.confirmedStarts.isEmpty)
      #expect(abandonedRig.press("startNewRecording"))
      #expect(await settleUntilObserved { abandonedRig.userStarts == [.zoom] })
      #expect(abandonedRig.confirmedStarts.isEmpty)

      // 4a. Skipped Stop (recording already idle right before Stop Task executes): Stop skips, clears
      // confirmedSwitchGrants BEFORE .stopFinished, and the follow-up Start uses requestStart (not requestConfirmedStart).
      let skippedStopToIdleRig = try Rig()
      skippedStopToIdleRig.phase = .recording(
        meetingID: UUID(), startedAt: skippedStopToIdleRig.clock)
      skippedStopToIdleRig.nonMicSwitchBlocked = false
      skippedStopToIdleRig.switchMicCheck = { .value(.authorized) }
      skippedStopToIdleRig.onPendingAttempt = {
        skippedStopToIdleRig.phase = .idle
      }
      skippedStopToIdleRig.zoomReady()
      #expect(skippedStopToIdleRig.press("yes"))
      #expect(
        await settleUntilObserved {
          skippedStopToIdleRig.starts == [.zoom]
            && !skippedStopToIdleRig.coordinator.refreshPendingForTesting
        })
      #expect(skippedStopToIdleRig.stops == 0)
      #expect(skippedStopToIdleRig.confirmedStarts.isEmpty)

      // 4b. Skipped Stop when setup invalidates: after Stop task drains, restoring setup and switching runs a fresh check.
      let skippedSetupRig = try Rig()
      skippedSetupRig.phase = .recording(meetingID: UUID(), startedAt: skippedSetupRig.clock)
      skippedSetupRig.nonMicSwitchBlocked = false
      skippedSetupRig.switchMicCheck = { .value(.authorized) }
      var readsAtStopCommand = Int.max
      skippedSetupRig.onPendingAttempt = {
        readsAtStopCommand = skippedSetupRig.evidenceReads.withLock { $0 }
        skippedSetupRig.settings.meetingOnboardingComplete = false
      }
      await skippedSetupRig.ongoingZoom()
      #expect(skippedSetupRig.press("yes"))
      #expect(
        await settleUntilObserved {
          skippedSetupRig.evidenceReads.withLock { $0 } > readsAtStopCommand
            && !skippedSetupRig.coordinator.refreshPendingForTesting
            && skippedSetupRig.panel.content == nil
        })
      #expect(skippedSetupRig.stops == 0)
      #expect(skippedSetupRig.confirmedStarts.isEmpty)

      skippedSetupRig.onPendingAttempt = nil
      skippedSetupRig.settings.meetingOnboardingComplete = true
      skippedSetupRig.advance(CallDetectionPolicy.questionInterval)
      await skippedSetupRig.ongoingZoom()
      #expect(skippedSetupRig.press("yes"))
      #expect(
        await settleUntilObserved {
          skippedSetupRig.stops == 1 && skippedSetupRig.confirmedStarts.count == 1
        })
      #expect(skippedSetupRig.switchMicChecks == 2)

      // 5a. Explicit .cancelled mic check outcome cleans up press claim, finishes coordinator task, and allows subsequent press on the same rig.
      let cancelledOutcomeRig = try Rig()
      cancelledOutcomeRig.phase = .recording(
        meetingID: UUID(), startedAt: cancelledOutcomeRig.clock)
      cancelledOutcomeRig.nonMicSwitchBlocked = false
      cancelledOutcomeRig.switchMicCheck = { .cancelled }
      cancelledOutcomeRig.zoomReady()
      #expect(cancelledOutcomeRig.press("yes"))
      #expect(
        await settleUntilObserved {
          cancelledOutcomeRig.finishedSwitchMicChecks == 1
            && !cancelledOutcomeRig.coordinator.refreshPendingForTesting
            && cancelledOutcomeRig.panel.content == nil
        })
      #expect(cancelledOutcomeRig.stops == 0)
      #expect(cancelledOutcomeRig.confirmedStarts.isEmpty)

      cancelledOutcomeRig.switchMicCheck = { .value(.authorized) }
      cancelledOutcomeRig.advance(CallDetectionPolicy.questionInterval)
      cancelledOutcomeRig.coordinator.simulate([
        .init(
          holder: .init(pid: 900_012, bundleID: "com.microsoft.teams2", input: .active),
          evidence: .call(family: .teams, room: "teams-cancelled"))
      ])
      cancelledOutcomeRig.advance(CallDetectionPolicy.questionReadiness)
      cancelledOutcomeRig.coordinator.simulate([
        .init(
          holder: .init(pid: 900_012, bundleID: "com.microsoft.teams2", input: .active),
          evidence: .call(family: .teams, room: "teams-cancelled"))
      ])
      #expect(cancelledOutcomeRig.press("yes"))
      #expect(
        await settleUntilObserved {
          cancelledOutcomeRig.stops == 1 && cancelledOutcomeRig.confirmedStarts.count == 1
        })
      #expect(cancelledOutcomeRig.confirmedStarts.first?.0 == .teams)
      #expect(cancelledOutcomeRig.switchMicChecks == 2)

      // 5b. Closing while in-flight mic check awaits releases press claim cleanly without stopping.
      let cancelRig = try Rig()
      cancelRig.phase = .recording(meetingID: UUID(), startedAt: cancelRig.clock)
      cancelRig.nonMicSwitchBlocked = false
      var entered = false
      var continuations:
        [CheckedContinuation<PermissionQueryOutcome<AVAuthorizationStatus>, Never>] = []
      cancelRig.switchMicCheck = {
        await withCheckedContinuation { cont in
          entered = true
          continuations.append(cont)
        }
      }
      cancelRig.zoomReady()
      #expect(cancelRig.panel.content.testName == "switchMeeting:Zoom")
      #expect(cancelRig.press("yes"))
      #expect(await settleUntilObserved { entered })
      #expect(cancelRig.press("close"))
      continuations.removeFirst().resume(returning: .value(.authorized))
      #expect(
        await settleUntilObserved {
          cancelRig.finishedSwitchMicChecks == 1
            && !cancelRig.coordinator.refreshPendingForTesting
            && cancelRig.panel.content == nil
        })
      #expect(cancelRig.stops == 0)
      #expect(cancelRig.confirmedStarts.isEmpty)

      // Subsequent Teams switch prompt is not stuck behind the abandoned claim and runs a fresh mic check.
      cancelRig.switchMicCheck = { .value(.authorized) }
      cancelRig.advance(CallDetectionPolicy.questionInterval)
      cancelRig.coordinator.simulate([
        .init(
          holder: .init(pid: 900_011, bundleID: "com.microsoft.teams2", input: .active),
          evidence: .call(family: .teams, room: "teams-1"))
      ])
      cancelRig.advance(CallDetectionPolicy.questionReadiness)
      cancelRig.coordinator.simulate([
        .init(
          holder: .init(pid: 900_011, bundleID: "com.microsoft.teams2", input: .active),
          evidence: .call(family: .teams, room: "teams-1"))
      ])
      #expect(cancelRig.press("yes"))
      #expect(
        await settleUntilObserved { cancelRig.stops == 1 && cancelRig.confirmedStarts.count == 1 })
      #expect(cancelRig.confirmedStarts.first?.0 == .teams)
      #expect(cancelRig.switchMicChecks == 2)
    }

    @Test("Debug call simulator accepts registered custom apps and rejects unregistered ones")
    func devControlCallsAcceptsRegisteredCustomApp() throws {
      let rig = try Rig()
      rig.settings.meetingCallDetection = CallDetectionPolicy.Mode.startByItself.rawValue
      let calls = DevControlCalls(sources: .init(coordinator: { rig.coordinator }))

      // Unregistered custom bundle ID is rejected.
      let rejected = calls.simulate([
        "holders": [
          ["bundleID": "com.vendor.dialer", "input": "active", "evidence": "call"]
        ]
      ])
      guard case .error(let code, _) = rejected,
        code == DevControlDispatcher.ErrorCode.badArgs.rawValue
      else {
        Issue.record("expected badArgs for unregistered custom app")
        return
      }

      // Register custom app and simulate its active call -> Ask card appears, recording stays idle.
      rig.settings.meetingCustomCallApps = ["com.vendor.dialer"]
      rig.coordinator.customCallAppsChanged()
      let holders: [String: Any] = [
        "holders": [
          ["bundleID": "com.vendor.dialer", "input": "active", "evidence": "call"]
        ]
      ]
      let accepted = calls.simulate(holders)
      guard case .ok = accepted else {
        Issue.record("expected ok for registered custom app")
        return
      }
      rig.advance(CallDetectionPolicy.questionReadiness)
      let state = calls.simulate(holders)
      guard case .ok(let payload, _) = state else {
        Issue.record("expected state payload")
        return
      }
      #expect(payload["panel"] as? String == "ask")
      #expect(rig.panel.content.testName.hasPrefix("ask:"))
      #expect(rig.confirmedStarts.isEmpty)
    }
  }
  extension CallPromptContent {
    /// A stable name for assertions: the card kind and the call's product name (#4232).
    @MainActor var testName: String {
      switch self {
      case .ask(let identity, _): "ask:\(identity.displayName)"
      case .switchMeeting(let identity): "switchMeeting:\(identity.displayName)"
      case .countdown(_, let seconds): "countdown:\(seconds)"
      case .endConfirmation: "endConfirmation"
      case .switchNotConfirmed: "switchNotConfirmed"
      case .notesWriting: "notesWriting"
      case .notesReady: "notesReady"
      case .fileReady: "fileReady"
      case .fileNeedsAttention: "fileNeedsAttention"
      case .manualStart(.microphone(let sound)):
        sound ? "manualStart:microphone+sound" : "manualStart:microphone"
      case .manualStart(let identity): "manualStart:\(identity.displayName)"
      case .needsAttention: "needsAttention"
      case .couldNotStart: "couldNotStart"
      case .noTranscriptionEngine: "noTranscriptionEngine"
      case .firstTip: "firstTip"
      case .lastTip(let app): "lastTip:\(app)"
      case .stillInMeeting(let seconds): "stillInMeeting:\(seconds)"
      }
    }
  }

  extension Optional where Wrapped == CallPromptContent {
    @MainActor var testName: String { self?.testName ?? "none" }
  }
#endif
