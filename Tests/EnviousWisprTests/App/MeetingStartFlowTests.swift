import AVFoundation
import EnviousWisprAppKitTestSupport
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprCore
@testable import EnviousWisprServices

/// #3972 C5 (coverage C5): when these fail, macOS's "record the sound your Mac plays" prompt
/// appears with no explanation, a microphone-only meeting waits on an explainer it does not
/// need, or one click starts two meetings.
@MainActor
@Suite(
  "Meeting Start and the call-sound explainer", .tags(.productOutcome), .timeLimit(.minutes(1)))
struct MeetingStartFlowTests {
  @MainActor
  final class Rig {
    var callSound = true
    var explained = false
    var idle = true
    var starts: [MeetingEntryPoint] = []
    var pageShown = 0
    var settings: SettingsManager?
    var startedWithCallSound: [Bool] = []
    var startedApps: [CallAppFamily?] = []
    let startedMeetingID = UUID()
    var microphoneUnasked = false
    var microphoneRequests = 0
    /// Runs while the macOS microphone prompt would be up.
    var onMicrophoneRequest: @MainActor () async -> Void = {}

    /// EnviousMeet's setup is finished (#4017); false locks every Start.
    var setUp = true
    var clock = Date(timeIntervalSinceReferenceDate: 1_000)
    var accepted: [CallDetectionPolicy.AcceptedStart] = []
    var settlements: [(CallDetectionPolicy.AcceptedStart, UUID?)] = []
    var onStart: @MainActor () async -> MeetingCoordinator.StartOutcome? = { nil }
    /// #4578: whether any speech engine is downloaded, and every no-engine card shown.
    var engineDownloaded = true
    var onEngineCheck: @MainActor () async -> Void = {}
    var noEngineCards = 0
    var micCheck: (@MainActor () async -> PermissionQueryOutcome<AVAuthorizationStatus>)?
    var micCheckCalls = 0
    var micPromptResult: Bool?
    var micPromptCalls = 0
    var startCheckedCalls: [PermissionQueryOutcome<AVAuthorizationStatus>] = []
    lazy var flow: MeetingStartFlow = {
      let promptMic: (@MainActor () async -> Bool)? =
        if micPromptResult == nil {
          nil
        } else {
          { [unowned self] in
            micPromptCalls += 1
            await onMicrophoneRequest()
            return micPromptResult ?? false
          }
        }
      return MeetingStartFlow(
        dependencies: .init(
          isSetUp: { [unowned self] in setUp },
          captureCallSound: { [unowned self] in settings?.meetingCaptureCallSound ?? callSound },
          isExplained: { [unowned self] in settings?.meetingCallSoundExplained ?? explained },
          markExplained: { [unowned self] in
            if let settings { settings.meetingCallSoundExplained = true } else { explained = true }
          },
          canStart: { [unowned self] in idle },
          start: { [unowned self] entry, callSound, callApp in
            starts.append(entry)
            startedApps.append(callApp)
            startedWithCallSound.append(callSound)
            idle = false
            if let outcome = await onStart() { return outcome }
            return .recording(meetingID: startedMeetingID)
          },
          microphoneNeedsAsking: { [unowned self] in microphoneUnasked },
          requestMicrophone: { [unowned self] in
            microphoneRequests += 1
            await onMicrophoneRequest()
            microphoneUnasked = false
          },
          showMeetingPage: { [unowned self] in pageShown += 1 },
          acceptedStartNow: { [unowned self] in clock },
          acceptedStart: { [unowned self] in accepted.append($0) },
          settledStart: { [unowned self] in settlements.append(($0, $1)) },
          hasTranscriptionEngine: { [unowned self] in
            await onEngineCheck()
            return engineDownloaded
          },
          showNoTranscriptionEngine: { [unowned self] in noEngineCards += 1 },
          checkMicrophone: { [unowned self] in
            micCheckCalls += 1
            if let micCheck { return await micCheck() }
            return .value(microphoneUnasked ? .notDetermined : .authorized)
          },
          promptMicrophone: promptMic,
          startChecked: { [unowned self] entry, callSound, callApp, micOutcome in
            startCheckedCalls.append(micOutcome)
            starts.append(entry)
            startedApps.append(callApp)
            startedWithCallSound.append(callSound)
            idle = false
            if let outcome = await onStart() { return outcome }
            return .recording(meetingID: startedMeetingID)
          }))
    }()
  }

  /// #4578: no speech engine, no meeting. When this fails, a meeting records audio nothing can
  /// transcribe, or a hand-started meeting does nothing and says nothing.
  @Test(
    "with no speech engine nothing records; a hand start shows the card, the call panel shows its own",
    arguments: [MeetingEntryPoint.menu, .history, .detected])
  func noEngineRecordsNothing(entryPoint: MeetingEntryPoint) async {
    let rig = Rig()
    rig.callSound = false
    rig.engineDownloaded = false
    #expect(await rig.flow.requestStart(from: entryPoint) == .noTranscriptionEngine)
    #expect(rig.starts.isEmpty && rig.accepted.isEmpty && rig.microphoneRequests == 0)
    #expect(rig.noEngineCards == (entryPoint == .detected ? 0 : 1))
    let fromPanel = Rig()
    fromPanel.callSound = false
    fromPanel.engineDownloaded = false
    #expect(
      await fromPanel.flow.requestStart(from: .menu, fromCallPanel: true) == .noTranscriptionEngine)
    #expect(fromPanel.noEngineCards == 0, "the call panel draws the card from the outcome")
  }

  /// #4578: an engine removed while the explainer waited stops the Continue before it records.
  @Test("an engine removed while the explainer waits stops Continue before anything records")
  func engineRemovedBeforeContinue() async {
    let rig = Rig()
    rig.callSound = true
    #expect(await rig.flow.requestStart(from: .menu) == .waitingForExplainer)
    rig.engineDownloaded = false
    #expect(await rig.flow.continueAfterExplainer() == .noTranscriptionEngine)
    #expect(rig.starts.isEmpty && rig.accepted.isEmpty)
    #expect(rig.noEngineCards == 1)
  }

  /// #4578: a Start cancelled during an engine check ends there. When this fails, a Start the
  /// user called off still opens the macOS prompt, shows the explainer, shows the no-engine
  /// card or records.
  @Test(
    "a Start cancelled during either engine check records, asks and shows nothing",
    arguments: [true, false])
  func cancelledDuringEngineCheck(engineDownloaded: Bool) async {
    // The first check, in `requestStart`: no prompt or explainer follows.
    let first = Rig()
    first.callSound = true
    first.microphoneUnasked = true
    first.engineDownloaded = engineDownloaded
    first.onEngineCheck = { first.flow.cancelExplainer() }
    #expect(await first.flow.requestStart(from: .menu) == .cancelled)
    #expect(first.microphoneRequests == 0 && first.flow.pendingExplainer == nil)
    #expect(first.starts.isEmpty && first.accepted.isEmpty && first.noEngineCards == 0)
    // The common boundary, after the explainer's Continue.
    let rig = Rig()
    rig.callSound = true
    #expect(await rig.flow.requestStart(from: .menu) == .waitingForExplainer)
    rig.engineDownloaded = engineDownloaded
    rig.onEngineCheck = { rig.flow.cancelExplainer() }
    #expect(await rig.flow.continueAfterExplainer() == .cancelled)
    #expect(rig.starts.isEmpty && rig.accepted.isEmpty && rig.noEngineCards == 0)
  }

  @Test(
    "Both direct and explainer Continue freeze acceptance after gates and before the recording dependency",
    arguments: [true, false])
  func acceptedBoundaryPrecedesStart(direct: Bool) async throws {
    let rig = Rig()
    rig.callSound = !direct
    rig.microphoneUnasked = true
    rig.onMicrophoneRequest = { #expect(rig.accepted.isEmpty) }
    rig.onStart = {
      let accepted = try? #require(rig.accepted.last)
      #expect(accepted?.route == .menu && accepted?.acceptedAt == rig.clock)
      #expect(
        rig.settlements.isEmpty, "acceptance is synchronous, settlement follows actual outcome")
      return nil
    }
    let first = await rig.flow.requestStart(from: .menu, callApp: .zoom)
    if !direct {
      #expect(first == .waitingForExplainer && rig.accepted.isEmpty)
      rig.clock = rig.clock.addingTimeInterval(7)
      #expect(
        await rig.flow.continueAfterExplainer()
          == .started(.recording(meetingID: rig.startedMeetingID)))
    } else {
      #expect(first == .started(.recording(meetingID: rig.startedMeetingID)))
    }
    #expect(rig.accepted.count == 1 && rig.settlements.count == 1)
    #expect(rig.settlements.first?.0 == rig.accepted.first)
    #expect(rig.settlements.first?.1 == rig.startedMeetingID)
    #expect(rig.starts == [.menu] && rig.startedApps == [.zoom])
  }

  @Test("A refused or superseded accepted request never publishes a successful recording UUID")
  func failedAcceptedOutcomeHasNoRecordingFact() async {
    for outcome in [MeetingCoordinator.StartOutcome.refused(.lowDisk), .superseded(meetingID: nil)]
    {
      let rig = Rig()
      rig.callSound = false
      rig.onStart = { outcome }
      #expect(await rig.flow.requestStart(from: .history) == .started(outcome))
      #expect(rig.accepted.count == 1 && rig.settlements.count == 1)
      #expect(rig.settlements.first?.0.route == .history && rig.settlements.first?.1 == nil)
    }
  }

  @Test(
    "Cancellation settles once and an old completion cannot overwrite a newer accepted generation")
  func acceptedCancellationAndLateCompletion() async {
    let rig = Rig()
    rig.callSound = false
    let gate = MeetingCoordinatorTests.Gate()
    defer { gate.open() }
    var startIndex = 0
    let newerID = UUID()
    rig.onStart = {
      startIndex += 1
      if startIndex == 1 {
        await gate.wait()
        return .recording(meetingID: rig.startedMeetingID)
      }
      return .recording(meetingID: newerID)
    }
    let old = Task { await rig.flow.requestStart(from: .menu) }
    await MeetingCoordinatorTests.eventually("accepted start parked", drainFiles: false) {
      gate.parked
    }
    let oldRequest = rig.accepted.first
    rig.flow.cancelExplainer()
    #expect(rig.settlements.count == 1 && rig.settlements.first?.1 == nil)
    rig.idle = true
    #expect(await rig.flow.requestStart(from: .history) == .started(.recording(meetingID: newerID)))
    let current = rig.accepted.last
    #expect(current?.generation != oldRequest?.generation)
    #expect(rig.settlements.count == 2 && rig.settlements.last?.0 == current)
    #expect(rig.settlements.last?.1 == newerID)
    gate.open()
    await old.value
    #expect(
      rig.settlements.count == 2 && rig.settlements.last?.1 == newerID,
      "the old start's actual result does not publish or clear newer provenance")
  }

  @Test("Requests blocked before acceptance do not publish pending or settled facts")
  func blockedStartHasNoAcceptedProvenance() async {
    let rig = Rig()
    rig.setUp = false
    #expect(await rig.flow.requestStart(from: .menu) == .setupRequired)
    #expect(rig.accepted.isEmpty && rig.settlements.isEmpty)
    rig.setUp = true
    rig.idle = false
    #expect(await rig.flow.requestStart(from: .history) == .notIdle)
    #expect(rig.accepted.isEmpty && rig.settlements.isEmpty)
    rig.idle = true
    rig.microphoneUnasked = true
    #expect(await rig.flow.requestStart(from: .detected, callApp: .zoom) == .needsAttention)
    #expect(rig.accepted.isEmpty && rig.settlements.isEmpty)
  }

  @Test("#4012: a Start that waits for the explainer keeps its call app")
  func explainerKeepsCallApp() async {
    let rig = Rig()
    #expect(await rig.flow.requestStart(from: .menu, callApp: .zoom) == .waitingForExplainer)
    await rig.flow.continueAfterExplainer()
    #expect(rig.startedApps == [.zoom])
  }

  @Test("#4012: a detected call never asks macOS or shows the explainer; it needs attention")
  func detectedStartNeverPrompts() async {
    let unasked = Rig()
    unasked.callSound = false
    unasked.microphoneUnasked = true
    #expect(unasked.flow.detectedStartIsBlocked())
    #expect(await unasked.flow.requestStart(from: .detected, callApp: .zoom) == .needsAttention)
    #expect(unasked.microphoneRequests == 0)
    #expect(unasked.starts.isEmpty)
    #expect(unasked.pageShown == 0)

    let unexplained = Rig()
    #expect(unexplained.flow.detectedStartIsBlocked())
    #expect(await unexplained.flow.requestStart(from: .detected, callApp: .zoom) == .needsAttention)
    #expect(unexplained.flow.pendingExplainer == nil)
    #expect(unexplained.starts.isEmpty)

    let ready = Rig()
    ready.explained = true
    #expect(!ready.flow.detectedStartIsBlocked())
    #expect(
      await ready.flow.requestStart(from: .detected, callApp: .zoom)
        == .started(.recording(meetingID: ready.startedMeetingID)))
    #expect(ready.starts == [.detected])
  }

  @Test("the first call-sound Start waits for the explainer; Continue starts it once")
  func explainerThenStart() async {
    let rig = Rig()
    await rig.flow.requestStart(from: .history)
    #expect(rig.starts.isEmpty)
    #expect(rig.flow.pendingExplainer == .history)
    #expect(rig.pageShown == 0)
    await rig.flow.continueAfterExplainer()
    #expect(rig.starts == [.history])
    #expect(rig.explained)
    #expect(rig.flow.pendingExplainer == nil)
    // A second Continue (a double click) starts nothing more.
    await rig.flow.continueAfterExplainer()
    #expect(rig.starts == [.history])
  }

  @Test("once explained, or with the call sound off, a Start goes straight through")
  func noExplainerNeeded() async {
    let explained = Rig()
    explained.explained = true
    await explained.flow.requestStart(from: .menu)
    #expect(explained.starts == [.menu])
    #expect(explained.pageShown == 0)

    let micOnly = Rig()
    micOnly.callSound = false
    await micOnly.flow.requestStart(from: .history)
    #expect(micOnly.starts == [.history])
    #expect(micOnly.explained == false, "a microphone-only Start explained nothing")
  }

  @Test("a menu Start that needs the explainer opens the page and keeps its menu entry point")
  func menuRoutesToPage() async {
    let rig = Rig()
    await rig.flow.requestStart(from: .menu)
    #expect(rig.pageShown == 1)
    #expect(rig.starts.isEmpty)
    // The page's own Start while the explainer shows does not replace the menu's request.
    await rig.flow.requestStart(from: .history)
    #expect(rig.flow.pendingExplainer == .menu)
    await rig.flow.continueAfterExplainer()
    #expect(rig.starts == [.menu])
  }

  @Test("cancel shows the explainer again next time; a meeting started meanwhile wins")
  func cancelAndSupersede() async {
    let rig = Rig()
    await rig.flow.requestStart(from: .history)
    rig.flow.cancelExplainer()
    #expect(rig.flow.pendingExplainer == nil)
    #expect(rig.explained == false)
    await rig.flow.continueAfterExplainer()
    #expect(rig.starts.isEmpty)

    await rig.flow.requestStart(from: .history)
    rig.idle = false  // another route started a meeting while the explainer showed
    await rig.flow.continueAfterExplainer()
    #expect(rig.starts.isEmpty)
    #expect(rig.flow.pendingExplainer == nil)
  }

  @Test("call sound switched off while the explainer shows: a microphone-only Start")
  func callSoundTurnedOffMeanwhile() async {
    let rig = Rig()
    await rig.flow.requestStart(from: .history)
    rig.callSound = false
    await rig.flow.continueAfterExplainer()
    #expect(rig.starts == [.history])
    #expect(rig.explained == false)
  }

  @Test("a direct Start ends a request still waiting on the explainer; its Continue does nothing")
  func directStartConsumesPending() async {
    for change in ["callSoundOff", "explainedElsewhere"] {
      let rig = Rig()
      await rig.flow.requestStart(from: .menu)
      #expect(rig.flow.pendingExplainer == .menu)
      if change == "callSoundOff" { rig.callSound = false } else { rig.explained = true }
      await rig.flow.requestStart(from: .history)
      #expect(rig.starts == [.history], "\(change)")
      #expect(rig.flow.pendingExplainer == nil, "\(change)")
      // That meeting ends; the old explainer's Continue must not start another.
      rig.idle = true
      await rig.flow.continueAfterExplainer()
      #expect(rig.starts == [.history], "\(change)")
    }
  }

  @Test("the Start carries the call-sound choice it was admitted with")
  func startCarriesTheAdmittedChoice() async {
    let micOnly = Rig()
    micOnly.callSound = false
    await micOnly.flow.requestStart(from: .history)
    #expect(micOnly.startedWithCallSound == [false])

    let explained = Rig()
    explained.explained = true
    await explained.flow.requestStart(from: .history)
    #expect(explained.startedWithCallSound == [true])

    // Switched off while the explainer showed: Continue starts microphone-only.
    let switched = Rig()
    await switched.flow.requestStart(from: .history)
    switched.callSound = false
    await switched.flow.continueAfterExplainer()
    #expect(switched.startedWithCallSound == [false])
  }

  @Test("a never-asked microphone is asked on Start; a meeting started meanwhile wins")
  func microphoneAskedOnStart() async {
    let rig = Rig()
    rig.explained = true
    rig.microphoneUnasked = true
    await rig.flow.requestStart(from: .history)
    #expect(rig.microphoneRequests == 1)
    #expect(rig.starts == [.history])

    let asked = Rig()
    asked.explained = true
    await asked.flow.requestStart(from: .history)
    #expect(asked.microphoneRequests == 0, "an answered microphone is never asked again")
    #expect(asked.starts == [.history])

    let superseded = Rig()
    superseded.explained = true
    superseded.microphoneUnasked = true
    superseded.onMicrophoneRequest = { superseded.idle = false }
    await superseded.flow.requestStart(from: .menu)
    #expect(superseded.microphoneRequests == 1)
    #expect(superseded.starts.isEmpty)

    let fix = Rig()
    await fix.flow.fixMicrophone()
    #expect(fix.microphoneRequests == 1)
    #expect(fix.starts.isEmpty, "Allow Microphone starts nothing")
  }

  @Test("Starts during the microphone prompt join the first; a cancelled one never starts")
  func overlappingStartsDuringThePrompt() async {
    for explained in [true, false] {
      let rig = Rig()
      rig.explained = explained
      rig.microphoneUnasked = true
      let prompt = MeetingCoordinatorTests.Gate()
      // Only the first prompt stays up; a second ask (the bug) returns at once and is counted.
      rig.onMicrophoneRequest = { if rig.microphoneRequests == 1 { await prompt.wait() } }
      let menu = Task { await rig.flow.requestStart(from: .menu) }
      await MeetingCoordinatorTests.eventually("prompt up") { prompt.parked }
      #expect(rig.flow.waitingForMicrophone == .menu)
      await rig.flow.requestStart(from: .history)
      #expect(rig.microphoneRequests == 1, "macOS is asked once")
      prompt.open()
      await menu.value
      #expect(rig.flow.waitingForMicrophone == nil)
      if explained {
        #expect(rig.starts == [.menu], "the first request keeps its entry point")
      } else {
        #expect(rig.starts.isEmpty)
        #expect(rig.flow.pendingExplainer == .menu)
      }
    }

    // Cancelled while the prompt is up: the Start that comes back starts nothing, now or later.
    let rig = Rig()
    rig.explained = true
    rig.microphoneUnasked = true
    let prompt = MeetingCoordinatorTests.Gate()
    rig.onMicrophoneRequest = { if rig.microphoneRequests == 1 { await prompt.wait() } }
    let start = Task { await rig.flow.requestStart(from: .history) }
    await MeetingCoordinatorTests.eventually("prompt up") { prompt.parked }
    rig.flow.cancelExplainer()
    prompt.open()
    await start.value
    #expect(rig.starts.isEmpty)
    await rig.flow.continueAfterExplainer()
    #expect(rig.starts.isEmpty)
  }

  @Test("no Start while a meeting is starting, recording or stopping")
  func busyRefuses() async {
    let rig = Rig()
    rig.idle = false
    await rig.flow.requestStart(from: .menu)
    #expect(rig.starts.isEmpty)
    #expect(rig.flow.pendingExplainer == nil)
    #expect(rig.pageShown == 0)
  }

  @Test("the explainer acknowledgement is saved in isolated settings and read back")
  func acknowledgementPersists() async throws {
    let defaults = try #require(
      TestDefaults.suite("ew.tests.3972.meetingStartFlow.\(UUID().uuidString)"))
    let settings = SettingsManager(defaults: defaults)
    #expect(settings.meetingCallSoundExplained == false)
    let rig = Rig()
    rig.settings = settings
    await rig.flow.requestStart(from: .history)
    await rig.flow.continueAfterExplainer()
    #expect(rig.starts == [.history])
    #expect(SettingsManager(defaults: defaults).meetingCallSoundExplained == true)
  }

  // MARK: - #4017 setup lock

  @Test("before setup, every Start route records nothing and shows the EnviousMeet page")
  func lockedStartRecordsNothing() async {
    for entry in [MeetingEntryPoint.menu, .history, .hotkey] {
      let rig = Rig()
      rig.setUp = false
      rig.microphoneUnasked = true
      let outcome = await rig.flow.requestStart(from: entry)
      #expect(outcome == .setupRequired)
      #expect(rig.starts.isEmpty)
      #expect(rig.microphoneRequests == 0)
      #expect(rig.flow.pendingExplainer == nil)
      #expect(rig.pageShown == 1)
    }
  }

  @Test("hotkey start opens the call-sound explainer in front and preserves entry_point hotkey")
  func hotkeyExplainerHandoff() async {
    let rig = Rig()
    rig.explained = false
    let first = await rig.flow.requestStart(from: .hotkey)
    #expect(first == .waitingForExplainer)
    #expect(rig.flow.pendingExplainer == .hotkey)
    #expect(rig.pageShown == 1)
    let resumed = await rig.flow.continueAfterExplainer()
    guard case .started(.recording) = resumed else {
      Issue.record("expected started recording, got \(resumed)")
      return
    }
    #expect(rig.starts == [.hotkey])
  }

  @Test("hotkey and menu starts reveal the EnviousMeet page when start is refused or fails")
  func hotkeyAndMenuRefusalShowMeetingPage() async {
    for entry in [MeetingEntryPoint.hotkey, .menu] {
      let rig = Rig()
      rig.explained = true
      rig.onStart = { .refused(.microphoneDenied) }
      let outcome = await rig.flow.requestStart(from: entry)
      #expect(outcome == .started(.refused(.microphoneDenied)))
      #expect(rig.pageShown == 1)
    }
  }

  @Test("setup reset while the explainer waits: Continue records nothing")
  func lockedContinueRecordsNothing() async {
    let rig = Rig()
    rig.explained = false
    await rig.flow.requestStart(from: .history)
    #expect(rig.flow.pendingExplainer == .history)
    rig.setUp = false
    let outcome = await rig.flow.continueAfterExplainer()
    #expect(outcome == .setupRequired)
    #expect(rig.starts.isEmpty)
    #expect(rig.flow.pendingExplainer == nil)
  }

  @Test("setup reset while macOS asks for the microphone: that Start records nothing")
  func lockedDuringMicrophonePrompt() async {
    let rig = Rig()
    rig.microphoneUnasked = true
    rig.onMicrophoneRequest = { [unowned rig] in rig.setUp = false }
    let outcome = await rig.flow.requestStart(from: .menu)
    #expect(outcome == .setupRequired)
    #expect(rig.starts.isEmpty)
    #expect(rig.flow.waitingForMicrophone == nil)
  }

  @Test("after setup, the same Start records")
  func unlockedStartRecords() async {
    let rig = Rig()
    rig.explained = true
    let outcome = await rig.flow.requestStart(from: .menu)
    #expect(outcome == .started(.recording(meetingID: rig.startedMeetingID)))
    #expect(rig.starts == [.menu])
  }

  @Test(
    "bounded mic check: detected vs user unavailable, prompt-only grant carry, cancel/setup resets, supplied bypass"
  )
  func offMainMicCheckAndRevalidation() async throws {
    // 1. Detected .unavailable -> .needsAttention with zero prompt/start.
    let detectedUnavailable = Rig()
    detectedUnavailable.callSound = false
    detectedUnavailable.micCheck = { .unavailable }
    #expect(await detectedUnavailable.flow.requestStart(from: .detected) == .needsAttention)
    #expect(detectedUnavailable.starts.isEmpty && detectedUnavailable.microphoneRequests == 0)

    // 2. User .unavailable -> skips prompt & explainer without clearing any existing explainer waiting on Continue.
    let userUnavailable = Rig()
    userUnavailable.explained = false
    userUnavailable.callSound = true
    userUnavailable.micCheck = { .value(.authorized) }
    #expect(await userUnavailable.flow.requestStart(from: .menu) == .waitingForExplainer)
    #expect(userUnavailable.flow.pendingExplainer == .menu)

    userUnavailable.micCheck = { .unavailable }
    userUnavailable.onStart = { .refused(.microphoneUnavailable) }
    #expect(
      await userUnavailable.flow.requestStart(from: .menu)
        == .started(.refused(.microphoneUnavailable)))
    #expect(userUnavailable.flow.pendingExplainer == .menu)
    #expect(userUnavailable.microphoneRequests == 0 && userUnavailable.micPromptCalls == 0)
    #expect(userUnavailable.startCheckedCalls == [.unavailable])

    userUnavailable.idle = true
    userUnavailable.onStart = { nil }
    #expect(
      await userUnavailable.flow.continueAfterExplainer()
        == .started(.recording(meetingID: userUnavailable.startedMeetingID)))
    #expect(userUnavailable.flow.pendingExplainer == nil)

    // 3a. Held mic check keeps @MainActor responsive and setup reset during check cancels cleanly (bounded entry).
    let resetDuringMic = Rig()
    resetDuringMic.callSound = false
    let enteredReset = BoundedWait.Signal()
    var resumeReset: CheckedContinuation<PermissionQueryOutcome<AVAuthorizationStatus>, Never>?
    resetDuringMic.micCheck = {
      await withCheckedContinuation { cont in
        resumeReset = cont
        enteredReset.fire()
      }
    }
    let pendingReset = Task { await resetDuringMic.flow.requestStart(from: .menu) }
    try await BoundedWait.until(enteredReset)
    resetDuringMic.setUp = false
    resumeReset?.resume(returning: .value(.authorized))
    #expect(await pendingReset.value == .setupRequired)
    #expect(resetDuringMic.starts.isEmpty)

    // 3b. Task cancellation while mic check is held returns .cancelled without prompting or starting.
    let cancelDuringMic = Rig()
    cancelDuringMic.callSound = false
    let enteredCancel = BoundedWait.Signal()
    var resumeCancel: CheckedContinuation<PermissionQueryOutcome<AVAuthorizationStatus>, Never>?
    cancelDuringMic.micCheck = {
      await withCheckedContinuation { cont in
        resumeCancel = cont
        enteredCancel.fire()
      }
    }
    let cancelledTask = Task { await cancelDuringMic.flow.requestStart(from: .menu) }
    try await BoundedWait.until(enteredCancel)
    cancelledTask.cancel()
    resumeCancel?.resume(returning: .value(.authorized))
    #expect(await cancelledTask.value == .cancelled)
    #expect(cancelDuringMic.starts.isEmpty && cancelDuringMic.microphoneRequests == 0)

    // 4. Setup reset during startAccepted's second engine read cancels with no coordinator call.
    let resetDuringSecondEngine = Rig()
    resetDuringSecondEngine.callSound = false
    resetDuringSecondEngine.micCheck = { .value(.authorized) }
    var engineChecks = 0
    resetDuringSecondEngine.onEngineCheck = {
      engineChecks += 1
      if engineChecks == 2 { resetDuringSecondEngine.setUp = false }
    }
    #expect(await resetDuringSecondEngine.flow.requestStart(from: .menu) == .setupRequired)
    #expect(engineChecks == 2 && resetDuringSecondEngine.starts.isEmpty)

    // 5. Supplied .authorized outcome skips checkMicrophone completely, and unasked uses prompt-only.
    let supplied = Rig()
    supplied.callSound = false
    supplied.micCheck = {
      Issue.record("supplied outcome must skip checkMicrophone")
      return .unavailable
    }
    #expect(
      await supplied.flow.requestStart(from: .detected, microphone: .value(.authorized))
        == .started(.recording(meetingID: supplied.startedMeetingID)))
    #expect(supplied.micCheckCalls == 0 && supplied.startCheckedCalls == [.value(.authorized)])

    let prompted = Rig()
    prompted.callSound = false
    prompted.micCheck = { .value(.notDetermined) }
    prompted.micPromptResult = true
    #expect(
      await prompted.flow.requestStart(from: .menu)
        == .started(.recording(meetingID: prompted.startedMeetingID)))
    #expect(prompted.micPromptCalls == 1 && prompted.microphoneRequests == 0)
    #expect(prompted.startCheckedCalls == [.value(.authorized)])
  }
}
