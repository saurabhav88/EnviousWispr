import ApplicationServices
import EnviousWisprCore
import EnviousWisprPostProcessing
import EnviousWisprServices
import EnviousWisprStorage
import Foundation
import Testing

@testable import EnviousWisprAppKit

// MARK: - Fakes

/// A scripted observer: edit observation only (#3106 PR A moved capture to the paste's arrival
/// session); events are fired by the test.
@MainActor
final class ObserverFake: PastedRegionObserving {
  private(set) var starts = 0
  private(set) var stops = 0
  private(set) var startedTargets: [PastedRegionTarget] = []
  private var onEvent: (@MainActor (PastedRegionEvent) -> Void)?
  var isObserving: Bool { onEvent != nil }

  static func target(pasted: String, pastedAtMs: Int, manual: Bool = false) -> PastedRegionTarget {
    // Built through the real locator on fake handles; the watcher never
    // touches the element.
    let scheduler = ObserverClock()
    let ax = CaptureAX(value: "Note: \(pasted) please", manual: manual)
    let observer = PastedRegionObserver(ax: ax, scheduler: scheduler)
    guard
      case .captured(let t) = observer.capture(pid: 42, pastedText: pasted, pastedAtMs: pastedAtMs)
    else { fatalError("fixture capture failed") }
    return t
  }

  func start(
    _ target: PastedRegionTarget, onEvent: @escaping @MainActor (PastedRegionEvent) -> Void
  ) {
    starts += 1
    startedTargets.append(target)
    self.onEvent = onEvent
  }
  func stop() {
    stops += 1
    onEvent = nil
  }
  /// What the fake flushes on `finish`: nil ends without a burst.
  var pendingRegionOnFinish: String?
  private(set) var finishes: [PastedRegionEndReason] = []
  func finish(_ reason: PastedRegionEndReason) {
    // Production stops BEFORE delivering the events.
    guard let handler = onEvent else { return }
    onEvent = nil
    finishes.append(reason)
    if let region = pendingRegionOnFinish { handler(.settled(region: region)) }
    handler(.ended(reason))
  }
  func fire(_ event: PastedRegionEvent) { onEvent?(event) }
  /// What the fake reports as the last loss detail (#3105); tests set it before firing an end.
  var lastEndDetail: PastedRegionEndDetail?
}

/// The paste's arrival session as #996 sees it (#3106 PR A): one scripted answer per request, the
/// requests recorded with the paste time they carried. `hold` parks a request until the test calls
/// `release(_:)`, to move the world while the watcher is awaiting its answer.
@MainActor
final class EditCaptureFake: PasteEditCapturing {
  var outcomes: [PastedRegionCaptureOutcome] = []
  private(set) var requests: [Int] = []
  var hold = false
  private var parked: CheckedContinuation<Void, Never>?
  /// Fires when a request arrives (before any hold), so a test waits on the subject, not on time.
  var onRequest: (@MainActor () -> Void)?

  func editWatchCapture(pastedAtMs: Int) async -> PastedRegionCaptureOutcome {
    requests.append(pastedAtMs)
    onRequest?()
    if hold {
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        parked = continuation
      }
    }
    return outcomes.isEmpty ? .ended(.captureUnsupported) : outcomes.removeFirst()
  }

  var isParked: Bool { parked != nil }
  private(set) var cancels = 0
  func cancelEditWatchCapture() { cancels += 1 }

  func release() {
    let continuation = parked
    parked = nil
    continuation?.resume()
  }
}

/// Minimal AX fake only used to build a real `PastedRegionTarget` fixture.
@MainActor
private final class CaptureAX: PastedRegionAXOperations {
  let value: String
  let manual: Bool
  init(value: String, manual: Bool) {
    self.value = value
    self.manual = manual
  }
  func isTrusted() -> Bool { true }
  func isProcessRunning(_ pid: pid_t) -> Bool { true }
  func applicationElement(pid: pid_t) -> AXUIElement { AXUIElementCreateApplication(pid) }
  func focusedElement(pid: pid_t) -> PastedRegionFocus {
    .element(AXUIElementCreateApplication(pid + 10_000))
  }
  func focusedElement(
    pid: pid_t, application: AXUIElement, budget: PasteLandingPrepareBudget
  ) -> PastedRegionFocus {
    guard budget.admit(application) else { return .queryFailed(.cannotComplete) }
    return focusedElement(pid: pid)
  }
  func setMessagingTimeout(_ element: AXUIElement, seconds: Double) -> Bool { true }
  func keyboardFocusRead(budget: PasteLandingPrepareBudget?) -> KeyboardFocusRead {
    .unreadable
  }
  func destinationActivity(
    pid: pid_t, capturedElement: AXUIElement?, mode: DestinationActivityMode,
    budget: PasteLandingPrepareBudget?
  ) -> DestinationActivity {
    DestinationActivityEvaluator.evaluate(
      pid: pid, capturedElement: capturedElement, mode: mode, front: { 42 },
      focus: { self.keyboardFocusRead(budget: budget) })
  }
  func destinationSwitchToken(pid: pid_t, budget: PasteLandingPrepareBudget?)
    -> DestinationSwitchToken
  {
    DestinationActivityEvaluator.switchToken(
      pid: pid, front: { 42 }, focus: { self.keyboardFocusRead(budget: budget) })
  }
  func subrole(of element: AXUIElement) -> SelectionReader.SubroleOutcome { .subrole(nil) }
  func supportsManualAccessibility(_ application: AXUIElement) -> Bool? { manual }
  func enableManualAccessibility(_ application: AXUIElement) -> Bool { true }
  func selectedRange(of element: AXUIElement) -> PastedRegionSelectedRange { .unavailable }
  func readValue(of element: AXUIElement) -> PastedRegionValueRead { .text(value) }
  // An `AXValue` host: the range reader is never consulted here.
  func characterCount(of element: AXUIElement) -> PastedRegionCountRead { .absent }
  func string(of element: AXUIElement, location: Int, length: Int) -> PastedRegionValueRead {
    .absent
  }
  // Not a web area: the text-marker reader is never consulted here (#3863).
  func role(of element: AXUIElement) -> String? { nil }
  func title(of element: AXUIElement) -> String? { nil }
  func placeholderTexts(of element: AXUIElement) -> [String] { [] }
  func textMarkerRange(of element: AXUIElement) -> PastedRegionMarkerRangeRead { .absent }
  func string(of element: AXUIElement, textMarkerRange: CFTypeRef) -> PastedRegionValueRead {
    .absent
  }
  func register(
    pid: pid_t, element: AXUIElement, application: AXUIElement,
    handler: @escaping @MainActor (PastedRegionAXNotification) -> Void
  ) -> (any PastedRegionAXRegistration)? { nil }
  // #3106 arrival-session reads: this fixture never reaches them, so each answers as a failure.
  func focusedElement(ofApplication application: AXUIElement) -> PastedRegionFocus {
    .queryFailed(.cannotComplete)
  }
  func pid(of element: AXUIElement) -> pid_t? { nil }
  func window(of element: AXUIElement) -> PastedRegionWindowRead { .failed(.cannotComplete) }
  func focusedWindow(of application: AXUIElement) -> PastedRegionWindowRead {
    .failed(.cannotComplete)
  }
  func registerLanding(
    pid: pid_t, element: AXUIElement?, application: AXUIElement,
    admit: @MainActor (AXUIElement) -> Bool,
    handler: @escaping @MainActor (PastedRegionAXNotification, AXUIElement) -> Void
  ) -> (any PastedRegionAXRegistration)? { nil }
}

@MainActor
final class ObserverClock: PastedRegionScheduling {
  var now = 0
  var nowMs: Int { now }
  @MainActor final class Work: PastedRegionScheduledWork { func cancel() {} }
  func schedule(afterMs: Int, _ action: @escaping @MainActor () -> Void)
    -> any PastedRegionScheduledWork
  {
    Work()
  }
}

/// A judge that answers from a script and records every request. The answer
/// can be held until the test releases it, to stage stale results.
final class JudgeFake: CorrectionJudging, @unchecked Sendable {
  private let lock = NSLock()
  private var _requests: [CorrectionJudgeRequest] = []
  var requests: [CorrectionJudgeRequest] { lock.withLock { _requests } }
  /// Verdict for every candidate id: true = correction.
  var answer: (Int) -> Bool = { _ in true }
  /// The score every decision carries (#3101); nil = a scoreless arm.
  var probability: Double?
  var bypass: CorrectionJudgeBypass?
  private var gate: CheckedContinuation<Void, Never>?
  var holdAnswers = false
  /// Hold the capabilities read too, to stage an interruption at that boundary.
  var holdCapabilities = false
  private var _capabilitiesRequests = 0
  var capabilitiesRequests: Int { lock.withLock { _capabilitiesRequests } }

  var capabilities: CorrectionJudgeCapabilities {
    get async {
      // The count and the parked continuation land under one lock, so a test
      // that saw the count can always release the hold. Counting first let a
      // release() arrive before the gate was stored and do nothing.
      if holdCapabilities {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
          lock.withLock {
            _capabilitiesRequests += 1
            gate = c
          }
        }
      } else {
        lock.withLock { _capabilitiesRequests += 1 }
      }
      return CorrectionJudgeCapabilities(canRunOnThisMac: true, executionIdentity: ["arm": "fake"])
    }
  }

  func judge(_ request: CorrectionJudgeRequest) async -> CorrectionJudgeOutcome {
    // Same pairing as `capabilities`: a visible request is always releasable.
    if holdAnswers {
      await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
        lock.withLock {
          _requests.append(request)
          gate = c
        }
      }
    } else {
      lock.withLock { _requests.append(request) }
    }
    if let bypass { return .bypass(bypass) }
    let answer = self.answer
    let probability = self.probability
    return .verdict(
      request.candidates.map {
        CorrectionJudgeDecision(
          id: $0.id, verdict: answer($0.id) ? .correctionAndSafe : .notCorrection,
          probability: probability)
      })
  }

  func release() {
    let c = lock.withLock { () -> CheckedContinuation<Void, Never>? in
      let c = gate
      gate = nil
      return c
    }
    c?.resume()
  }
}

/// Parks until the watcher's deferred work has produced `count` telemetry
/// events, with a fail-fast deadline (the subject announces through the spy).
@MainActor
func waitForEvents(_ spy: LearnTelemetrySpy, count: Int, deadlineMs: Int = 2000) async -> Bool {
  let start = ContinuousClock.now
  while spy.events.count < count {
    if ContinuousClock.now - start > .milliseconds(deadlineMs) { return false }
    await Task.yield()
  }
  return true
}

/// Parks until `condition` holds, with a fail-fast deadline. Every party here
/// is on the main actor, so a yield gives the watcher's deferred task its turn.
@MainActor
func waitUntil(deadlineMs: Int = 2000, _ condition: @MainActor () -> Bool) async -> Bool {
  let start = ContinuousClock.now
  while !condition() {
    if ContinuousClock.now - start > .milliseconds(deadlineMs) { return false }
    await Task.yield()
  }
  return true
}

// MARK: - Watcher

@MainActor
@Suite(
  "ObservedCorrectionWatcher (#996 steps 1–7)", .tags(.productOutcome, .localParallel), .serialized)
struct ObservedCorrectionWatcherTests {
  typealias T = TelemetryService.LearnFromEditsTelemetry

  let observer = ObserverFake()
  /// Every paste in a test carries this one scripted session; its queue answers in order.
  let edits = EditCaptureFake()
  let clock = ObserverClock()
  let judge = JudgeFake()
  let library = LearnedLibraryFake()
  let presenter = LearnedPresenterSpy()
  let telemetry = LearnTelemetrySpy()
  /// #3975: the per-pair learning memory, on its own temporary file.
  let memory = LearnMemory.forTests()
  let coordinator: LearnedCorrectionCoordinator
  let saira = CustomWord(canonical: "Saira")

  final class Knobs {
    var toggle = true
    var judgeAvailable = true
    /// Production: the AFM judge's own deadline plus one second. A test that
    /// holds the judge shortens it so a wedged judge is proven bounded fast.
    var judgeDeadlineSeconds: Double = WordSuggestionService.correctionJudgeDeadlineSeconds + 1
    /// #3423: the front application and, when set, a confirmed focus owner in another process.
    var frontmost: ActiveApplication? = ActiveApplication(
      pid: 42, bundleID: "com.apple.Notes", isFocusOwner: false)
    var owner: ActiveApplication? = nil
  }
  let knobs = Knobs()

  init() {
    library.userWords = [saira]
    coordinator = LearnedCorrectionCoordinator(
      vocabulary: library.access, memory: memory, telemetry: telemetry)
    coordinator.attach(presenter: presenter)
  }

  /// Ended rows so far. A row follows every settle accepted before it, so once the next one is
  /// out, those settles were handled (#4930 phase 6).
  var endedRows: Int {
    telemetry.events.filter { if case .observationEnded = $0 { true } else { false } }.count
  }

  /// The live "Saira" word after a learn: the sound-alike landed and is marked.
  func learnedSaira() -> CustomWord? { library.userWords.first { $0.id == saira.id } }

  func makeWatcher() -> ObservedCorrectionWatcher {
    let judge = judge
    let knobs = knobs
    let observer = observer
    let clock = clock
    let library = library
    var deps = ObservedCorrectionWatcherDependencies(
      isLearnFromEditsOn: { knobs.toggle },
      selectJudge: {
        knobs.judgeAvailable ? SelectedCorrectionJudge(arm: .rules, judge: judge) : nil
      },
      // The real supplier rule, over the knobs: front first, the owner only when front is not
      // the destination's bundle.
      activeApplications: { destination in
        DestinationActivityEvaluator.activeApplications(
          front: knobs.frontmost, destinationBundleID: destination,
          focus: {
            guard let owner = knobs.owner else { return .unreadable }
            return .focused(
              element: AXUIElementCreateApplication(owner.pid), ownerPID: owner.pid)
          },
          application: { pid in knobs.owner.flatMap { $0.pid == pid ? $0 : nil } })
      },
      observer: observer,
      nowMs: { clock.nowMs },
      userWords: { library.userWords },
      packTerms: { library.packTerms },
      coordinator: coordinator,
      memory: memory,
      telemetry: telemetry)
    deps.judgeDeadlineSeconds = knobs.judgeDeadlineSeconds
    return ObservedCorrectionWatcher(dependencies: deps)
  }

  func paste(
    _ text: String = "Ask sarah today", bundle: String? = "com.apple.Notes",
    language: String? = "en", takeID: String? = nil
  )
    -> PasteCompletionEvent
  {
    PasteCompletionEvent(
      pastedText: text, destinationBundleID: bundle, language: language, editCapture: edits,
      takeID: takeID)
  }

  @Test(
    "the synchronous callback never captures: toggle off and an active watch are the only two immediate skips, emitted deferred"
  )
  func synchronousChecks() async {
    let watcher = makeWatcher()
    knobs.toggle = false
    watcher.pasteCompleted(paste())
    #expect(telemetry.events.isEmpty, "the skip is deferred")
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(telemetry.events == [.skipped(.toggleOff)])
    #expect(edits.requests.isEmpty && watcher.isWatching == false)

    knobs.toggle = true
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))
    ]
    watcher.pasteCompleted(paste())
    #expect(watcher.isWatching, "reserved before the deferred task runs")
    watcher.pasteCompleted(paste())
    #expect(await waitForEvents(telemetry, count: 2))
    #expect(telemetry.events.last == .skipped(.watchActive))
    #expect(await waitUntil { observer.starts == 1 })
    #expect(edits.requests.count == 1)
  }

  @Test(
    "gate order in the deferred task: model, destination, then the observer's own skips; no language gate"
  )
  func gateOrder() async {
    let watcher = makeWatcher()
    knobs.judgeAvailable = false
    watcher.pasteCompleted(paste())
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(telemetry.events.last == .skipped(.modelUnavailable))

    // A second paste with no judge clears its watch but reports nothing: the
    // selection is fixed for the launch and the first row already said it.
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { !watcher.isWatching })
    #expect(telemetry.events.count == 1, "model_unavailable is reported once per launch")

    knobs.judgeAvailable = true
    // No language gate (founder 2026-09-21, every language): an unknown or
    // undetermined dictation language reaches the destination gate like any
    // other, and is reported by THAT gate's reason, never as a language skip.
    knobs.frontmost = ActiveApplication(pid: 7, bundleID: "com.apple.Mail", isFocusOwner: false)
    watcher.pasteCompleted(paste(bundle: "com.apple.Notes", language: "xx"))
    #expect(await waitForEvents(telemetry, count: 2))
    #expect(telemetry.events.last == .skipped(.destinationMismatch))
    watcher.pasteCompleted(paste(bundle: "com.apple.Notes", language: nil))
    #expect(await waitForEvents(telemetry, count: 3))
    #expect(telemetry.events.last == .skipped(.destinationMismatch))

    // No app blocklist (founder 2026-09-19): a terminal is watched like any
    // app; only the destination identity gate applies.
    watcher.pasteCompleted(paste(bundle: "com.apple.Terminal"))
    #expect(await waitForEvents(telemetry, count: 4))
    #expect(telemetry.events.last == .skipped(.destinationMismatch), "mismatch, not a blocklist")
    #expect(edits.requests.isEmpty, "no Accessibility work before the gates pass")

    knobs.frontmost = ActiveApplication(pid: 42, bundleID: "com.apple.Notes", isFocusOwner: false)
    // Past the gates the watcher asks the paste's arrival session ONCE; the session owns the
    // capture grace (#3106 PR A, `PasteArrivalCaptureTests`). Its final answers map to the
    // watcher's skips and ends as before.
    edits.outcomes = [
      .skipped(.secureField), .skipped(.noFocusedElement), .ended(.dictatedTextNotFound),
    ]
    watcher.pasteCompleted(paste())
    #expect(await waitForEvents(telemetry, count: 5))
    #expect(telemetry.events.last == .skipped(.secureField))
    #expect(edits.requests.count == 1)
    watcher.pasteCompleted(paste())
    #expect(await waitForEvents(telemetry, count: 6))
    #expect(telemetry.events.last == .skipped(.noFocusedElement))
    #expect(edits.requests.count == 2)
    watcher.pasteCompleted(paste())
    #expect(await waitForEvents(telemetry, count: 7))
    #expect(telemetry.events.last == .observationEnded(.dictatedTextNotFound, 0, .other))
    #expect(edits.requests.count == 3)
    #expect(observer.starts == 0)
  }

  @Test(
    "an owner-only destination is watched; a same-bundle front destination keeps legacy selection (#3423)"
  )
  func focusOwnerDestination() async {
    let watcher = makeWatcher()
    let captured = PastedRegionCaptureOutcome.captured(
      ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))
    edits.outcomes = [captured, captured, captured]
    knobs.frontmost = ActiveApplication(pid: 7, bundleID: "com.apple.Mail", isFocusOwner: false)
    knobs.owner = ActiveApplication(pid: 42, bundleID: "com.apple.Notes", isFocusOwner: true)
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 }, "owner-only destination, not front")
    observer.finish(.focusChanged)
    #expect(await waitUntil { !watcher.isWatching })

    // Same bundle in front (pid 7) and as the owner (pid 42): the front app is the destination's
    // bundle, so it is selected with no focus read, as before #3423; a field captured from pid 42
    // is another process, so the watch is skipped.
    knobs.frontmost = ActiveApplication(
      pid: 7, bundleID: "com.apple.Notes", isFocusOwner: false)
    let before = telemetry.events.count
    watcher.pasteCompleted(paste())
    #expect(await waitForEvents(telemetry, count: before + 1))
    #expect(telemetry.events.last == .skipped(.destinationMismatch))
    #expect(observer.starts == 1)
  }

  /// Starts a paste whose capture request parks, and returns once the request has arrived: the
  /// watcher is now awaiting the session, and the test can move the world before `release()`.
  func pasteAndPark(_ watcher: ObservedCorrectionWatcher, takeID: String? = nil) async {
    edits.hold = true
    let edits = edits
    await withCheckedContinuation { (arrived: CheckedContinuation<Void, Never>) in
      edits.onRequest = {
        edits.onRequest = nil
        arrived.resume()
      }
      watcher.pasteCompleted(paste(takeID: takeID))
    }
  }

  @Test("the watcher asks only after every gate, including a judge-capability answer that is late")
  func captureWaitsForTheGates() async {
    judge.holdCapabilities = true
    let watcher = makeWatcher()
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { judge.capabilitiesRequests == 1 })
    #expect(edits.requests.isEmpty, "no Accessibility work while the capability answer is pending")
    judge.release()
    #expect(await waitUntil { observer.starts == 1 })
    #expect(edits.requests.count == 1, "asked once, after the gate")
  }

  @Test("the toggle going off while the session answers: one toggle_off, no start")
  func toggleOffDuringTheAwait() async {
    let watcher = makeWatcher()
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    await pasteAndPark(watcher)
    knobs.toggle = false
    watcher.learnFromEditsChanged(isOn: false)
    #expect(edits.cancels == 1, "the pending capture stops reading")
    edits.release()
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(telemetry.events == [.skipped(.toggleOff)])
    #expect(edits.requests.count == 1 && observer.starts == 0)
    #expect(watcher.isWatching == false && watcher.toggledOffMidWatch == 1)
    // The watcher's own toggle re-read after the await finds the watch already cancelled.
    #expect(await waitUntil { !edits.isParked })
    #expect(telemetry.events.count == 1)
  }

  @Test("a dictation starting while the session answers: one next_dictation_started row, no start")
  func recordingStartDuringTheAwait() async {
    let watcher = makeWatcher()
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    await pasteAndPark(watcher)
    watcher.recordingStarted()
    #expect(edits.cancels == 1, "the pending capture stops reading")
    edits.release()
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(telemetry.events == [.observationEnded(.nextDictationStarted, 0, .other)])
    #expect(await waitUntil { !edits.isParked })
    #expect(observer.starts == 0 && watcher.isWatching == false)
  }

  @Test("every watcher row carries its own paste's take id, the join key to the app (#3105)")
  func rowsCarryTheirTakeID() async {
    let watcher = makeWatcher()
    knobs.toggle = false
    watcher.pasteCompleted(paste(takeID: "TAKE-A"))
    #expect(await waitForEvents(telemetry, count: 1))
    knobs.toggle = true
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    await pasteAndPark(watcher, takeID: "TAKE-B")
    watcher.recordingStarted()
    edits.release()
    #expect(await waitForEvents(telemetry, count: 2))
    #expect(
      telemetry.events == [
        .skipped(.toggleOff), .observationEnded(.nextDictationStarted, 0, .other),
      ])
    #expect(telemetry.takeIDs == ["TAKE-A", "TAKE-B"])
  }

  @Test(
    "an observer-decided loss carries its detail to the row; any other end carries none (#3105)")
  func lossDetailReachesTheRow() async {
    let watcher = makeWatcher()
    let lost = PastedRegionEndDetail(
      region: .init(
        side: "after", hits: 0, needleUTF16: 64, valueUTF16: 1844, valueRows: 39,
        distinctUnits: 3, longestRun: 60))
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste(takeID: "TAKE-L"))
    #expect(await waitUntil { observer.starts == 1 })
    observer.lastEndDetail = lost
    observer.fire(.ended(.regionRemoved))
    #expect(await waitForEvents(telemetry, count: 1))
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste(takeID: "TAKE-F"))
    #expect(await waitUntil { observer.starts == 2 })
    observer.fire(.ended(.focusChanged))
    #expect(await waitForEvents(telemetry, count: 2))
    #expect(telemetry.regionDetails == [lost, nil], "a stale detail never rides on another end")
    #expect(telemetry.takeIDs == ["TAKE-L", "TAKE-F"])
  }

  @Test("the judge removed while the session answers: the capture stops, no start, no row")
  func modelLossDuringTheAwait() async {
    let watcher = makeWatcher()
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    await pasteAndPark(watcher)
    watcher.modelBecameUnavailable()
    #expect(edits.cancels == 1, "the pending capture stops reading")
    edits.release()
    #expect(await waitUntil { !edits.isParked })
    #expect(await waitUntil { watcher.isWatching == false })
    #expect(observer.starts == 0 && telemetry.events.isEmpty)
  }

  @Test("a destination change while the session answers: destination_mismatch, no start")
  func destinationChangeDuringTheAwait() async {
    let watcher = makeWatcher()
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    await pasteAndPark(watcher)
    knobs.frontmost = ActiveApplication(pid: 7, bundleID: "com.apple.Mail", isFocusOwner: false)
    edits.release()
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(telemetry.events.last == .skipped(.destinationMismatch))
    #expect(observer.starts == 0 && watcher.isWatching == false)
  }

  @Test("a stale answer never starts a watch on a later take")
  func staleAnswerStartsNothing() async {
    let watcher = makeWatcher()
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    await pasteAndPark(watcher)
    // The take ends (a new dictation), and the old answer then arrives.
    watcher.recordingStarted()
    edits.release()
    #expect(await waitUntil { !edits.isParked })
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(observer.starts == 0, "the old answer started nothing")
  }

  @Test("the request carries the paste's own time, whenever it is asked")
  func captureKeepsThePasteTime() async throws {
    let watcher = makeWatcher()
    clock.now = 1_000
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 1_000))]
    watcher.pasteCompleted(paste())
    clock.now = 9_000
    #expect(await waitUntil { observer.starts == 1 })
    #expect(edits.requests == [1_000], "the ORIGINAL paste time, not the time of the request")
    let started = try #require(observer.startedTargets.first)
    #expect(started.pastedAtMs == 1_000)
  }

  @Test("a delivered event without a session is ended as unsupported, never captured")
  func noSessionIsUnsupported() async {
    let watcher = makeWatcher()
    watcher.pasteCompleted(
      PasteCompletionEvent(pastedText: "Ask sarah today", destinationBundleID: "com.apple.Notes"))
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(telemetry.events.last == .observationEnded(.captureUnsupported, 0, .other))
    #expect(observer.starts == 0)
  }

  @Test(
    "a settled edit is aligned, filtered, judged once and saved at once with an Undo pill; the same snapshot settles nothing new"
  )
  func settledBurstSaves() async throws {
    let watcher = makeWatcher()
    clock.now = 500
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 500))
    ]
    watcher.pasteCompleted(paste())
    // The paste instant is stamped from the observer clock BEFORE deferral: a
    // clock moved after the callback does not change it.
    clock.now = 9_000
    #expect(await waitUntil { observer.starts == 1 })
    #expect(edits.requests.first == 500)

    observer.fire(.changed(region: "Ask Saira today"))
    observer.fire(.settled(region: "Ask Saira today"))
    #expect(await waitForEvents(telemetry, count: 2))
    #expect(judge.requests.count == 1)
    let request = try #require(judge.requests.first)
    #expect(
      request.candidates.map(\.original) == ["sarah"]
        && request.candidates.map(\.replacement) == ["Saira"])
    #expect(
      request.context == "Ask sarah today" && request.language == "en",
      "the judge's `Sentence:` is the PASTED text; the edit reaches it only as the pair")
    #expect(telemetry.events.contains(.judged(.rules, .verdict, 1, 1)))
    #expect(telemetry.events.contains(.added(.existingWord, .judge)))
    #expect(presenter.offers.count == 1 && presenter.offers.first?.canonical == "Saira")
    #expect(presenter.offers.first?.kind == .updated && presenter.offers.first?.wordID == saira.id)
    let live = try #require(learnedSaira())
    #expect(live.aliases == ["sarah"] && live.learnedAliases == ["sarah"], "saved and marked")
    #expect(coordinator.undoRecord?.pillID == presenter.offers.first?.id)

    // The identical snapshot settling again is not a new burst.
    observer.fire(.settled(region: "Ask Saira today"))
    await Task.yield()
    #expect(judge.requests.count == 1)
    observer.fire(.ended(.focusChanged))
    // The row follows the settles accepted before it, which now run after a read of the memory.
    #expect(
      await waitUntil { telemetry.events.last == .observationEnded(.focusChanged, 1, .native) })
    #expect(watcher.isWatching == false)
  }

  @Test(
    "#3101: weak evidence holds back a correction below the higher score; strong evidence for the same text saves it with no second judge call"
  )
  func weakEvidenceHeldThenReleased() async throws {
    let watcher = makeWatcher()
    judge.probability = 0.80
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })

    observer.fire(.changed(region: "Ask Saira today"))
    observer.fire(.settled(region: "Ask Saira today", evidence: .weak))
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(
      telemetry.events.contains(.judged(.rules, .verdict, 1, 0)), "accepted counts both gates")
    #expect(telemetry.judgedEvidence == [.weak])
    #expect(presenter.offers.isEmpty, "held back: nothing saved on weak evidence at p 0.80")

    // The same unchanged text now ends in a strong way (a send): saved, not re-judged.
    observer.fire(.settled(region: "Ask Saira today", evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(judge.requests.count == 1)
    #expect(presenter.offers.first?.canonical == "Saira")
    // Released once: another strong settle saves nothing more.
    observer.fire(.settled(region: "Ask Saira today", evidence: .strong))
    await Task.yield()
    #expect(presenter.offers.count == 1 && judge.requests.count == 1)
  }

  @Test(
    "#3101: a held-back fix whose capitals change later is saved with the spelling the text holds at release"
  )
  func weakHeldSavesCurrentSpelling() async throws {
    let watcher = makeWatcher()
    judge.probability = 0.80
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask zorab today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })

    observer.fire(.changed(region: "Ask saurabh today"))
    observer.fire(.settled(region: "Ask saurabh today", evidence: .weak))
    #expect(await waitForEvents(telemetry, count: 1))
    observer.fire(.changed(region: "Ask Saurabh today"))
    observer.fire(.settled(region: "Ask Saurabh today", evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(
      presenter.offers.first?.canonical == "Saurabh",
      "the spelling at release, not the held lowercase one")
  }

  @Test("#3101: a held-back fix survives an edit to the NEIGHBOURING word that merges into one run")
  func weakHeldSurvivesNeighbourEdit() async throws {
    let watcher = makeWatcher()
    judge.probability = 0.80
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })

    observer.fire(.changed(region: "Ask Saira today"))
    observer.fire(.settled(region: "Ask Saira today", evidence: .weak))
    #expect(await waitForEvents(telemetry, count: 1))
    judge.answer = { _ in false }  // the merged "sarah today -> Saira tomorrow" run is refused
    observer.fire(.changed(region: "Ask Saira tomorrow"))
    observer.fire(.settled(region: "Ask Saira tomorrow", evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(presenter.offers.first?.canonical == "Saira")
  }

  @Test(
    "#3101: a held-back fix survives an edit to another word and is saved on the next strong settle"
  )
  func weakHeldSurvivesAnotherEdit() async throws {
    let watcher = makeWatcher()
    judge.probability = 0.80
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah about today", pastedAtMs: 0))
    ]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })

    observer.fire(.changed(region: "Ask Saira about today"))
    observer.fire(.settled(region: "Ask Saira about today", evidence: .weak))
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(presenter.offers.isEmpty)
    // Another word changes, then the text is sent: Saira is still there.
    judge.answer = { _ in false }
    observer.fire(.changed(region: "Ask Saira about tomorrow"))
    observer.fire(.settled(region: "Ask Saira about tomorrow", evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(presenter.offers.first?.canonical == "Saira")
  }

  @Test(
    "#3101: a send that arrives while the weak-evidence judge call is still running makes its answer strong"
  )
  func strongEvidenceBeforeTheAnswer() async throws {
    let watcher = makeWatcher()
    judge.probability = 0.80
    judge.holdAnswers = true
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })

    observer.fire(.changed(region: "Ask Saira today"))
    observer.fire(.settled(region: "Ask Saira today", evidence: .weak))
    #expect(await waitUntil { judge.requests.count == 1 })
    // Sent before the judge answers, then the watch ends.
    observer.fire(.settled(region: "Ask Saira today", evidence: .strong))
    observer.fire(.ended(.textboxEmptied))
    judge.release()
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(judge.requests.count == 1)
    #expect(telemetry.events.contains(.judged(.rules, .verdict, 1, 1)))
    #expect(telemetry.judgedEvidence == [.strong])
  }

  @Test("a half-typed fix that only deletes letters never reaches the judge and is counted (#3105)")
  func deletionOnlyEditIsWithheldAndCounted() async {
    let watcher = makeWatcher()
    edits.outcomes = [
      .captured(
        ObserverFake.target(pasted: "One more try, maybe if I do fewer words.", pastedAtMs: 0))
    ]
    watcher.pasteCompleted(paste("One more try, maybe if I do fewer words."))
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.changed(region: "One more try, maybe if I drds."))
    observer.fire(.settled(region: "One more try, maybe if I drds."))
    await Task.yield()
    #expect(judge.requests.isEmpty, "a deletion-only run is not judged")
    // A second settled snapshot that still holds the same half-typed run, with
    // another word changed, does not count it again (Codex PR-1 review r3).
    observer.fire(.changed(region: "One more try, maybe if I drds!"))
    observer.fire(.settled(region: "One more try, maybe if I drds!"))
    await Task.yield()
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { !watcher.isWatching })
    #expect(await waitUntil { telemetry.unfinishedEditCounts.last == 1 })
  }

  @Test(
    "two bursts at most, two judge calls at most, and burst two never re-sends burst one's pair")
  func twoBurstLimit() async {
    let watcher = makeWatcher()
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah about the invoice", pastedAtMs: 0))
    ]
    watcher.pasteCompleted(paste("Ask sarah about the invoice"))
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.settled(region: "Ask Saira about the invoice"))
    #expect(await waitForEvents(telemetry, count: 2))
    #expect(judge.requests.count == 1)
    // Burst two: the first pair again plus a new one; only the new one is sent.
    observer.fire(.settled(region: "Ask Saira about the invoyce"))
    #expect(await waitForEvents(telemetry, count: 4))
    #expect(judge.requests.count == 2)
    #expect(judge.requests.last?.candidates.map(\.original) == ["invoice"])
    // Burst three is ignored entirely.
    observer.fire(.settled(region: "Ask Saira about the invoyces"))
    await Task.yield()
    await Task.yield()
    #expect(judge.requests.count == 2)
    observer.fire(.ended(.ceilingElapsed))
    #expect(
      await waitUntil { telemetry.events.last == .observationEnded(.ceilingElapsed, 2, .native) })
  }

  @Test(
    "a judge that never answers is bounded: the call is reported as a deadline bypass and nothing is proposed"
  )
  func wedgedJudgeIsBounded() async throws {
    knobs.judgeDeadlineSeconds = 0.05
    let watcher = makeWatcher()
    judge.holdAnswers = true
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))
    ]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.changed(region: "Ask Saira today"))
    observer.fire(.settled(region: "Ask Saira today"))
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(judge.requests.count == 1, "the judge was asked once")
    #expect(telemetry.events.last == .judged(.rules, .deadline, 1, 0))
    #expect(presenter.offers.isEmpty && library.saves.isEmpty)
    judge.release()  // the abandoned call finishes in the background; its answer is discarded
    await Task.yield()
    #expect(telemetry.events.filter { if case .judged = $0 { true } else { false } }.count == 1)
  }

  @Test("a judge answer for a superseded paste is dropped as stale and proposes nothing")
  func staleResult() async {
    let watcher = makeWatcher()
    judge.holdAnswers = true
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0)),
      .skipped(.secureField),
    ]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.settled(region: "Ask Saira today"))
    #expect(await waitUntil { judge.requests.count == 1 })
    // A new dictation finishes the observation through the observer (the
    // held answer stays valid, #996 cursor-aware settling); the NEW PASTE is
    // what supersedes it.
    watcher.recordingStarted()
    #expect(telemetry.events.last == .observationEnded(.nextDictationStarted, 1, .native))
    #expect(observer.finishes == [.nextDictationStarted] && observer.stops == 0)
    watcher.pasteCompleted(paste())
    judge.release()
    #expect(await waitForEvents(telemetry, count: 2))
    #expect(await waitUntil { watcher.staleResults == 1 })
    #expect(presenter.offers.isEmpty && library.saves.isEmpty)
    #expect(
      telemetry.events.filter { if case .judged = $0 { return true } else { return false } }.isEmpty
    )
  }

  /// Holds one queued dictionary command until `open()`.
  @MainActor final class QueueHold {
    private var waiter: CheckedContinuation<Void, Never>?
    private var opened = false
    var isWaiting: Bool { waiter != nil }
    func wait() async {
      guard !opened else { return }
      await withCheckedContinuation { waiter = $0 }
    }
    func open() {
      opened = true
      waiter?.resume()
      waiter = nil
    }
  }

  @Test(
    "a learn waiting behind another dictionary command is dropped when the toggle goes off or the text changes meanwhile (#4086)"
  )
  func queuedLearnRechecksTheWatch() async {
    // Toggle off while the learn waits: nothing saved, no pill.
    let watcher = makeWatcher()
    let hold = QueueHold()
    library.holdNextAction = hold.wait
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.settled(region: "Ask Saira today"))
    #expect(await waitUntil { hold.isWaiting })
    knobs.toggle = false
    watcher.learnFromEditsChanged(isOn: false)
    hold.open()
    #expect(await waitUntil { watcher.staleResults == 1 })
    #expect(presenter.offers.isEmpty && library.saves.isEmpty)

    // The user keeps typing while the learn waits: the learn is about older text.
    knobs.toggle = true
    let watcher2 = makeWatcher()
    let hold2 = QueueHold()
    library.holdNextAction = hold2.wait
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Call sarah now", pastedAtMs: 0))]
    watcher2.pasteCompleted(paste("Call sarah now"))
    #expect(await waitUntil { observer.starts == 2 })
    observer.fire(.settled(region: "Call Saira now"))
    #expect(await waitUntil { hold2.isWaiting })
    observer.fire(.changed(region: "Call Sairaa now"))
    hold2.open()
    #expect(await waitUntil { watcher2.staleResults == 1 })
    #expect(presenter.offers.isEmpty && library.saves.isEmpty)

    // Nothing changed while the learn waits: it is learned as before.
    observer.fire(.ended(.focusChanged))
    let watcher3 = makeWatcher()
    let hold3 = QueueHold()
    library.holdNextAction = hold3.wait
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Meet sarah soon", pastedAtMs: 0))]
    watcher3.pasteCompleted(paste("Meet sarah soon"))
    #expect(await waitUntil { observer.starts == 3 })
    observer.fire(.settled(region: "Meet Saira soon"))
    #expect(await waitUntil { hold3.isWaiting })
    hold3.open()
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(watcher3.staleResults == 0)
  }

  @Test(
    "a text change while the judge thinks makes the answer stale; a natural observer ending does not"
  )
  func revisionStaleness() async {
    let watcher = makeWatcher()
    judge.holdAnswers = true
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.settled(region: "Ask Saira today"))
    #expect(await waitUntil { judge.requests.count == 1 })
    // The user keeps typing: a newer revision supersedes the held answer.
    observer.fire(.changed(region: "Ask Sairaa today"))
    judge.release()
    #expect(await waitUntil { watcher.staleResults == 1 })
    #expect(presenter.offers.isEmpty)

    // Second watch: the observer ENDS naturally while the judge thinks; the
    // settled snapshot is still evidence, so the answer is used.
    observer.fire(.ended(.focusChanged))
    let watcher2 = makeWatcher()
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Call sarah now", pastedAtMs: 0))]
    watcher2.pasteCompleted(paste("Call sarah now"))
    #expect(await waitUntil { observer.starts == 2 })
    observer.fire(.settled(region: "Call Saira now"))
    #expect(await waitUntil { judge.requests.count == 2 })
    observer.fire(.ended(.ceilingElapsed))
    judge.release()
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(watcher2.staleResults == 0)
  }

  @Test(
    "a dictation after the observer ended on its own keeps the held answer and adds no second observation row"
  )
  func dictationAfterNaturalEnd() async {
    let watcher = makeWatcher()
    judge.holdAnswers = true
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.settled(region: "Ask Saira today"))
    #expect(await waitUntil { judge.requests.count == 1 })
    observer.fire(.ended(.focusChanged))
    #expect(telemetry.events == [.observationEnded(.focusChanged, 1, .native)])
    // The user dictates again while the judge still holds: the snapshot is
    // evidence about the paste it came from, so the answer stays valid
    // (#996 cursor-aware settling); the ended observation is not re-reported.
    watcher.recordingStarted()
    #expect(observer.stops == 0 && observer.finishes.isEmpty && telemetry.events.count == 1)
    judge.release()
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(watcher.staleResults == 0)
    #expect(
      telemetry.events.filter { if case .observationEnded = $0 { true } else { false } }.count == 1)
  }

  @Test(
    "toggle off is honoured without an observer event: through the setting entry point, after the judge answers, and after the capabilities read"
  )
  func toggleOffWithoutObserverEvent() async {
    // 1. The settings observer entry point while the judge holds.
    let watcher = makeWatcher()
    judge.holdAnswers = true
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.settled(region: "Ask Saira today"))
    #expect(await waitUntil { judge.requests.count == 1 })
    knobs.toggle = false
    watcher.learnFromEditsChanged(isOn: false)
    #expect(observer.stops == 1 && watcher.isWatching == false && watcher.toggledOffMidWatch == 1)
    #expect(telemetry.events == [.skipped(.toggleOff)])
    watcher.learnFromEditsChanged(isOn: false)
    #expect(watcher.toggledOffMidWatch == 1 && telemetry.events.count == 1, "idempotent")
    judge.release()
    #expect(await waitUntil { watcher.staleResults == 1 })
    #expect(presenter.offers.isEmpty && telemetry.events.count == 1)

    // 2. No entry point call at all: the setting is re-read when the answer lands.
    knobs.toggle = true
    let watcher2 = makeWatcher()
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Call sarah now", pastedAtMs: 0))]
    watcher2.pasteCompleted(paste("Call sarah now"))
    #expect(await waitUntil { observer.starts == 2 })
    observer.fire(.settled(region: "Call Saira now"))
    #expect(await waitUntil { judge.requests.count == 2 })
    knobs.toggle = false
    judge.release()
    #expect(await waitUntil { watcher2.staleResults == 1 })
    #expect(observer.stops == 2 && watcher2.toggledOffMidWatch == 1)
    #expect(telemetry.events == [.skipped(.toggleOff), .skipped(.toggleOff)])
    #expect(presenter.offers.isEmpty)

    // 3. Off during the capabilities read: nothing is captured, the paste is a skip.
    knobs.toggle = true
    judge.holdAnswers = false
    judge.holdCapabilities = true
    let watcher3 = makeWatcher()
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher3.pasteCompleted(paste())
    #expect(await waitUntil { judge.capabilitiesRequests == 3 })
    knobs.toggle = false
    judge.release()
    #expect(await waitForEvents(telemetry, count: 3))
    #expect(telemetry.events.last == .skipped(.toggleOff))
    #expect(
      edits.requests.count == 2 && watcher3.isWatching == false, "no AX work after the toggle")
  }

  @Test(
    "a dictation right after a settled burst does not void it: the observation ends as next_dictation and the burst is still judged and proposed"
  )
  func dictationAfterSettledBurstStillProposes() async {
    let watcher = makeWatcher()
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.settled(region: "Ask Saira today"))
    // Same turn, before the judge task gets the main actor. The snapshot is
    // evidence about THIS paste; the next dictation does not change that
    // (Wispr Flow's second stop signal, Codex r30).
    watcher.recordingStarted()
    #expect(
      await waitUntil {
        telemetry.events.first == .observationEnded(.nextDictationStarted, 1, .native)
      })
    #expect(observer.finishes == [.nextDictationStarted])
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(presenter.offers.first?.canonical == "Saira")
    #expect(watcher.staleResults == 0)
  }

  @Test(
    "a dictation while a fix is pending (seen, not yet settled) flushes it through the observer and proposes it"
  )
  func dictationFlushesPendingFix() async {
    let watcher = makeWatcher()
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.changed(region: "Ask Saira today"))
    observer.pendingRegionOnFinish = "Ask Saira today"
    watcher.recordingStarted()
    #expect(observer.finishes == [.nextDictationStarted])
    #expect(
      await waitUntil {
        telemetry.events.first == .observationEnded(.nextDictationStarted, 1, .native)
      })
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(presenter.offers.first?.canonical == "Saira")
    // A second recordingStarted after the end is a no-op: one row, no cancel.
    watcher.recordingStarted()
    #expect(
      telemetry.events.filter { if case .observationEnded = $0 { true } else { false } }.count == 1)
  }

  @Test(
    "a presenter that starts a dictation inside the first pill ends the observation as next_dictation; the rest of the answer is still saved"
  )
  func reentrantDictationDuringOffer() async {
    let watcher = makeWatcher()
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah about the invoice", pastedAtMs: 0))
    ]
    presenter.onOffer = { _ in watcher.recordingStarted() }
    watcher.pasteCompleted(paste("Ask sarah about the invoice"))
    #expect(await waitUntil { observer.starts == 1 })
    // Two pairs in one burst, both judged as corrections.
    observer.fire(.settled(region: "Ask Saira about the invoyce"))
    #expect(await waitUntil { presenter.offers.count == 2 })
    #expect(judge.requests.first?.candidates.count == 2)
    #expect(library.saves.count == 2 && library.userWords.count == 2, "both pairs landed")
    #expect(watcher.staleResults == 0)
    #expect(observer.finishes == [.nextDictationStarted])
    #expect(telemetry.events.contains(.observationEnded(.nextDictationStarted, 1, .native)))
    #expect(
      telemetry.events.filter {
        $0 == .added(.existingWord, .judge) || $0 == .added(.newWord, .judge)
      }.count == 2)
  }

  @Test("a bypass is reported as its own outcome, never as 'all false', and saves nothing")
  func bypass() async {
    let watcher = makeWatcher()
    judge.bypass = .deadline
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))
    ]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.settled(region: "Ask Saira today"))
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(telemetry.events.last == .judged(.rules, .deadline, 1, 0))
    #expect(presenter.offers.isEmpty)
  }

  @Test(
    "a pair the word already covers is filtered before the judge; a pair undone once is learned again, a second Undo blocks it (#3975)"
  )
  func coveredAndUndone() async throws {
    library.userWords = [CustomWord(canonical: "Saira", aliases: ["sarah"])]
    let watcher = makeWatcher()
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))
    ]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.settled(region: "Ask Saira today"))
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { !watcher.isWatching })
    #expect(await waitForEvents(telemetry, count: 1), "the end row follows the settle's filtering")
    #expect(judge.requests.isEmpty, "nothing eligible remained after the filter")
    #expect(presenter.offers.isEmpty && library.saves.isEmpty)

    // Learn, undo, fix again: the pair is offered again.
    library.userWords = [saira]
    let watcher2 = makeWatcher()
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))
    ]
    watcher2.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 2 })
    observer.fire(.settled(region: "Ask Saira today"))
    #expect(await waitUntil { presenter.offers.count == 1 })
    let pill = try #require(presenter.offers.first)
    await #expect(coordinator.undoThroughClaim(pillID: pill.id) == .undone)
    #expect(learnedSaira()?.aliases.isEmpty == true)
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { !watcher2.isWatching })

    let watcher3 = makeWatcher()
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))
    ]
    watcher3.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 3 })
    observer.fire(.settled(region: "Ask Saira today"))
    #expect(await waitUntil { presenter.offers.count == 2 }, "learned again after Undo")
    #expect(learnedSaira()?.learnedAliases == ["sarah"])

    // #3975: the second Undo blocks the pair; the next fix is not judged or saved.
    let pill2 = try #require(presenter.offers.last)
    await #expect(coordinator.undoThroughClaim(pillID: pill2.id) == .undone)
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { !watcher3.isWatching })
    let requestsBefore = judge.requests.count
    let watcher4 = makeWatcher()
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))
    ]
    watcher4.pasteCompleted(paste(takeID: "TAKE-4"))
    #expect(await waitUntil { observer.starts == 4 })
    observer.fire(.settled(region: "Ask Saira today"))
    #expect(await waitUntil { telemetry.events.contains(.blockedSeen("TAKE-4")) })
    #expect(judge.requests.count == requestsBefore && presenter.offers.count == 2)
    #expect(learnedSaira()?.aliases.isEmpty == true)
  }

  // MARK: Repeat learn and blocks (#3975)

  private static let cenitKey = CorrectionPairKey.make(original: "senate", corrected: "CENIT")

  /// One watched paste of "Ask senate today", settled on `region` with `evidence`.
  private func watchedPaste(
    _ watcher: ObservedCorrectionWatcher, starts: Int, pasted: String = "Ask senate today",
    takeID: String? = nil
  ) async {
    edits.outcomes = [.captured(ObserverFake.target(pasted: pasted, pastedAtMs: 0))]
    watcher.pasteCompleted(paste(pasted, takeID: takeID))
    #expect(await waitUntil { observer.starts == starts })
  }

  @Test(
    "a strong refusal is remembered and the same fix in a later paste is learned with no judge call and via=repeat"
  )
  func strongRefusalThenRepeatLearns() async throws {
    judge.answer = { _ in false }
    let first = makeWatcher()
    await watchedPaste(first, starts: 1)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    #expect(await waitUntil { memory.entry(Self.cenitKey)?.judgeRefusals == 1 })
    #expect(presenter.offers.isEmpty)
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { !first.isWatching })

    let second = makeWatcher()
    await watchedPaste(second, starts: 2)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(judge.requests.count == 1, "the repeat was not judged")
    #expect(presenter.offers.first?.canonical == "CENIT")
    #expect(telemetry.events.contains(.added(.newWord, .repeat)))
  }

  @Test("a refusal on weak evidence, or a judge bypass, is not remembered")
  func weakRefusalOrBypassIsNotRemembered() async {
    judge.answer = { _ in false }
    let weak = makeWatcher()
    await watchedPaste(weak, starts: 1)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .weak))
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(memory.entry(Self.cenitKey) == nil)
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { !weak.isWatching })

    judge.bypass = .unavailable
    let bypass = makeWatcher()
    await watchedPaste(bypass, starts: 2)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    #expect(await waitForEvents(telemetry, count: 3))
    #expect(memory.entry(Self.cenitKey) == nil)
  }

  @Test(
    "a weak refusal is remembered once a strong settle confirms the same text, whichever arrives first; a text changed before the send records nothing"
  )
  func weakRefusalConfirmedByStrongSettle() async {
    judge.answer = { _ in false }
    // The answer arrives first, then the send.
    let answerFirst = makeWatcher()
    await watchedPaste(answerFirst, starts: 1)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .weak))
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(memory.entry(Self.cenitKey) == nil, "not yet: the edit may be unfinished")
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    #expect(await waitUntil { memory.entry(Self.cenitKey)?.judgeRefusals == 1 })
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { !answerFirst.isWatching })
    await memory.forgetAll()

    // The send arrives while the judge is still thinking.
    judge.holdAnswers = true
    let sendFirst = makeWatcher()
    await watchedPaste(sendFirst, starts: 2)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .weak))
    #expect(await waitUntil { judge.requests.count == 2 })
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    judge.release()
    #expect(await waitUntil { memory.entry(Self.cenitKey)?.judgeRefusals == 1 })
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { !sendFirst.isWatching })
    await memory.forgetAll()
    judge.holdAnswers = false

    // The user retyped before sending: the refused pair is gone, nothing is remembered.
    let changed = makeWatcher()
    await watchedPaste(changed, starts: 3)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .weak))
    // The weak refusal is held before the text changes (the answer is not dropped as stale).
    #expect(
      await waitUntil {
        telemetry.events.filter { if case .judged = $0 { true } else { false } }.count == 3
      })
    observer.fire(.changed(region: "Ask senate today"))
    observer.fire(.settled(region: "Ask senate today", evidence: .strong))
    let rows = endedRows
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { endedRows > rows })
    #expect(memory.entry(Self.cenitKey) == nil)
  }

  @Test(
    "a final strong settle held behind the memory, then the end, still records its weak refusal: the next paste's repeat bypasses the judge (#4930 phase 6)"
  )
  func finalSettleThenEndBehindHeldMemory() async throws {
    judge.answer = { _ in false }
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .weak))
    #expect(await waitForEvents(telemetry, count: 1))
    #expect(memory.entry(Self.cenitKey) == nil, "a weak refusal waits for a strong settle")

    let hold = WorkerHold()
    memory.afterCommitForTesting = { hold.park() }
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    observer.fire(.ended(.focusChanged))
    try await BoundedWait.until(hold.reached)
    #expect(!watcher.isWatching, "the end closed ingress")
    #expect(telemetry.events.count == 1, "the ended row waits behind the held settle")

    // The next paste, with the memory still held: its settle queues behind the first.
    await watchedPaste(watcher, starts: 2)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    hold.open()
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(
      judge.requests.count == 1, "the refusal was remembered, so the repeat skipped the judge")
    #expect(telemetry.events.contains(.added(.newWord, .repeat)))
    #expect(memory.entry(Self.cenitKey)?.judgeRefusals == 1)
  }

  /// A weak refusal booked, then a strong settle held at its read of the memory (#4930 phase 6).
  private func heldStrongSettle() async throws -> (
    watcher: ObservedCorrectionWatcher, hold: WorkerHold
  ) {
    judge.answer = { _ in false }
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .weak))
    #expect(await waitForEvents(telemetry, count: 1))
    let hold = WorkerHold()
    memory.afterCommitForTesting = { hold.park() }
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    try await BoundedWait.until(hold.reached)
    return (watcher, hold)
  }

  @Test(
    "a Forget admitted while a settle waits for its read goes first: the old refusal is not written after it (#4930 phase 6)"
  )
  func forgetBeforeHeldRefusal() async throws {
    let (_, hold) = try await heldStrongSettle()
    let forget = memory.admitForgetAll()
    observer.fire(.ended(.focusChanged))
    hold.open()
    #expect(await forget.result())
    #expect(await waitUntil { endedRows == 1 }, "the end row follows the held settle")
    // A refusal admitted by the settle would be ahead of this read in the memory's order.
    _ = await memory.admitRefresh().result()
    #expect(memory.entry(Self.cenitKey) == nil, "the refusal did not recreate what Forget cleared")
  }

  @Test(
    "a strong settle held before its judge, then Forget: the judge's refusal is not written; a settle accepted after Forget records (#4930 phase 6)"
  )
  func forgetBeforeHeldJudgeRefusal() async throws {
    judge.answer = { _ in false }
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1)
    let hold = WorkerHold()
    memory.afterCommitForTesting = { hold.park() }
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    try await BoundedWait.until(hold.reached)
    let forget = memory.admitForgetAll()
    hold.open()
    #expect(await forget.result())
    #expect(await waitForEvents(telemetry, count: 1), "the judge answered after Forget")
    _ = await memory.admitRefresh().result()  // behind any refusal the answer admitted
    #expect(memory.entry(Self.cenitKey) == nil, "the pre-Forget settle's refusal was dropped")

    observer.fire(.ended(.focusChanged))
    await watchedPaste(watcher, starts: 2)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    #expect(
      await waitUntil { memory.entry(Self.cenitKey)?.judgeRefusals == 1 }, "a new settle records")
  }

  @Test(
    "a settle whose text is stale reserves nothing: the current settle still saves the repeat (#4930 phase 6)"
  )
  func staleSettleDoesNotReserveThePair() async throws {
    await memory.recordJudgeRefusal(Self.cenitKey)
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1)
    let hold = WorkerHold()
    memory.afterCommitForTesting = { hold.park() }
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    try await BoundedWait.until(hold.reached)
    // The user edits again while the first settle waits for its read.
    observer.fire(.changed(region: "Ask  CENIT today"))
    observer.fire(.settled(region: "Ask  CENIT today", evidence: .strong))
    hold.open()
    #expect(await waitUntil { presenter.offers.count == 1 }, "the current settle saved the repeat")
    #expect(judge.requests.isEmpty)
  }

  @Test(
    "a weak hold survives a strong settle whose text moved on: the next settle learns it (#4930 phase 6)"
  )
  func weakHoldSurvivesAStaleRelease() async throws {
    await memory.recordJudgeRefusal(Self.cenitKey)
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1)
    let hold = WorkerHold()
    memory.afterCommitForTesting = { hold.park() }
    observer.fire(.settled(region: "Ask CENIT today", evidence: .weak))  // the repeat is held
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))  // releases it, later
    try await BoundedWait.until(hold.reached)
    // The user edits a neighboring word while that release waits, then another strong settle.
    observer.fire(.changed(region: "Ask  CENIT today"))
    observer.fire(.settled(region: "Ask  CENIT today", evidence: .strong))
    hold.open()
    #expect(await waitUntil { presenter.offers.count == 1 }, "the retained correction learned")
    #expect(judge.requests.isEmpty)
  }

  /// Counts the memory commands a test has seen.
  private final class CommandCount: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int {
      lock.withLock {
        count += 1
        return count
      }
    }
  }

  @Test(
    "an edit during the dictionary action's final read rejects the learn but keeps the pair: the next settle learns it (#4930 phase 6)"
  )
  func editDuringFinalReadKeepsThePair() async throws {
    await memory.recordJudgeRefusal(Self.cenitKey)
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1)
    let hold = WorkerHold()
    let commands = CommandCount()
    // Command 1 is the settle's read; command 2 is the learn's final read, held.
    memory.afterCommitForTesting = { if commands.next() == 2 { hold.park() } }
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    try await BoundedWait.until(hold.reached)
    observer.fire(.changed(region: "Ask  CENIT today"))
    observer.fire(.settled(region: "Ask  CENIT today", evidence: .strong))
    hold.open()
    #expect(await waitUntil { presenter.offers.count == 1 }, "the retained correction learned")
    #expect(judge.requests.isEmpty)
  }

  @Test(
    "a judge answer dropped because the text moved gives its pair back: the next settle is judged (#4930 phase 6)"
  )
  func staleJudgeAnswerGivesThePairBack() async throws {
    judge.holdAnswers = true
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    #expect(await waitUntil { judge.requests.count == 1 })
    observer.fire(.changed(region: "Ask  CENIT today"))
    judge.holdAnswers = false
    judge.release()
    #expect(await waitUntil { watcher.staleResults > 0 }, "the answer was dropped as stale")
    observer.fire(.settled(region: "Ask  CENIT today", evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 }, "the pair was judged again and saved")
    #expect(judge.requests.count == 2)
  }

  // MARK: Look-alike repeats (#5281)

  /// The founder's two garbles of one word: the earlier one refused or said no to, the later one
  /// fixed in a later paste.
  private static let firstGarble = CorrectionPairKey.make(
    original: "Vesperize", corrected: "WisprEyes")
  private static let lookAlikeKey = CorrectionPairKey.make(
    original: "Visparize", corrected: "WisprEyes")
  private static let lookAlikeFixed = "Ask WisprEyes today"

  private func lookAlikePaste(_ watcher: ObservedCorrectionWatcher, starts: Int) async {
    await watchedPaste(watcher, starts: starts, pasted: "Ask Visparize today")
  }

  /// The watcher finished handling `saves` saves (saved, blocked, kept or dropped) and none of
  /// them learned a word.
  private func savedNothing(_ watcher: ObservedCorrectionWatcher, saves: Int = 1) async -> Bool {
    await waitUntil { watcher.savesFinished >= saves } && presenter.offers.isEmpty
  }

  /// The watcher finished handling `answers` judge answers (here, refusals) and nothing was
  /// learned.
  private func judgedNothingLearned(_ watcher: ObservedCorrectionWatcher, answers: Int = 1) async
    -> Bool
  {
    await waitUntil { watcher.judgeAnswersFinished >= answers } && presenter.offers.isEmpty
  }

  @Test(
    "a look-alike fix in a later paste learns with no judge call and via=repeat_look_alike, after a refusal, a no, or a block with no refusal",
    arguments: [0, 1, 2])
  func lookAlikeLearnsInALaterPaste(nos: Int) async {
    if nos == 0 {
      await memory.recordJudgeRefusal(Self.firstGarble)
    } else {
      for _ in 0..<nos { await memory.recordUndo(Self.firstGarble) }
    }
    let watcher = makeWatcher()
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(judge.requests.isEmpty, "not judged")
    #expect(telemetry.events.contains(.added(.newWord, .repeatLookAlike)))
  }

  @Test(
    "two look-alike fixes in one paste: the first refusal does not teach the second, which is judged"
  )
  func lookAlikeNeedsALaterPaste() async {
    judge.answer = { _ in false }
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1, pasted: "Ask Vesperize and Visparize today")
    observer.fire(.settled(region: "Ask WisprEyes and Visparize today", evidence: .strong))
    #expect(await waitUntil { memory.entry(Self.firstGarble)?.judgeRefusals == 1 })
    observer.fire(.changed(region: "Ask WisprEyes and WisprEyes today"))
    observer.fire(.settled(region: "Ask WisprEyes and WisprEyes today", evidence: .strong))
    #expect(await waitUntil { judge.requests.count == 2 }, "the second fix was judged")
    #expect(await judgedNothingLearned(watcher, answers: 2))
  }

  @Test(
    "a paste spends at most two look-alike checks across its settles, a miss included; a third look-alike is judged and an exact repeat still learns"
  )
  func lookAlikeBudgetPerPaste() async {
    judge.answer = { _ in false }
    await memory.recordJudgeRefusal(Self.firstGarble)
    await memory.recordJudgeRefusal(
      CorrectionPairKey.make(original: "Kalvoren", corrected: "Calvora"))
    await memory.recordJudgeRefusal(Self.cenitKey)
    let watcher = makeWatcher()
    await watchedPaste(
      watcher, starts: 1, pasted: "Ask Gorblex and Visparize then Kalvoran and senate today")
    // Settle 1: Gorblex -> Zenthora has no witness (check 1, a miss, judged); Visparize ->
    // WisprEyes has one (check 2, learned with no judge call).
    let first = "Ask Zenthora and WisprEyes then Kalvoran and senate today"
    observer.fire(.settled(region: first, evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 && judge.requests.count == 1 })
    #expect(judge.requests.first?.candidates.map(\.original) == ["Gorblex"])
    // Settle 2: Kalvoran -> Calvora has a witness but the budget is spent, so it is judged;
    // senate -> CENIT is an exact repeat and learns.
    let second = "Ask Zenthora and WisprEyes then Calvora and CENIT today"
    observer.fire(.changed(region: second))
    observer.fire(.settled(region: second, evidence: .strong))
    #expect(await waitUntil { judge.requests.count == 2 && presenter.offers.count == 2 })
    #expect(judge.requests.last?.candidates.map(\.original) == ["Kalvoran"])
    #expect(telemetry.events.filter { $0 == .added(.newWord, .repeatLookAlike) }.count == 1)
    #expect(telemetry.events.contains(.added(.newWord, .repeat)))
  }

  @Test(
    "a strong settle whose text moved while it read the memory spends no look-alike check; the current settle learns both"
  )
  func staleSettleSpendsNoCheck() async throws {
    judge.answer = { _ in false }
    await memory.recordJudgeRefusal(Self.firstGarble)
    await memory.recordJudgeRefusal(
      CorrectionPairKey.make(original: "Kalvoren", corrected: "Calvora"))
    let worker = WorkerHold()
    let watcher = makeWatcher()
    defer {
      worker.open()
      withExtendedLifetime(watcher) {}
    }
    await watchedPaste(watcher, starts: 1, pasted: "Ask Visparize and Kalvoran today")
    memory.afterCommitForTesting = { worker.park() }
    observer.fire(.settled(region: "Ask WisprEyes and Calvora today", evidence: .strong))
    try await BoundedWait.until(worker.reached)
    memory.afterCommitForTesting = nil
    // The user edits again while the first settle waits for its read of the memory.
    let current = "Ask  WisprEyes and Calvora today"
    observer.fire(.changed(region: current))
    observer.fire(.settled(region: current, evidence: .strong))
    worker.open()
    #expect(await waitUntil { presenter.offers.count == 2 }, "both look-alikes learned")
    #expect(judge.requests.isEmpty)
  }

  @Test("an exact repeat keeps precedence over a look-alike witness")
  func exactRepeatFirst() async {
    await memory.recordJudgeRefusal(Self.firstGarble)
    await memory.recordJudgeRefusal(Self.lookAlikeKey)
    let watcher = makeWatcher()
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(telemetry.events.contains(.added(.newWord, .repeat)))
    #expect(!telemetry.events.contains(.added(.newWord, .repeatLookAlike)))
  }

  @Test("a lowercase new word still goes to the judge, and a blocked current pair is never saved")
  func shapeAndBlockStillApply() async {
    judge.answer = { _ in false }
    await memory.recordJudgeRefusal(
      CorrectionPairKey.make(original: "Vesperize", corrected: "wispreyes"))
    let lower = makeWatcher()
    await lookAlikePaste(lower, starts: 1)
    observer.fire(.settled(region: "Ask wispreyes today", evidence: .strong))
    #expect(await waitUntil { judge.requests.count == 1 }, "judged as today")
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { !lower.isWatching })

    await memory.recordJudgeRefusal(Self.firstGarble)
    await memory.recordUndo(Self.lookAlikeKey)
    await memory.recordUndo(Self.lookAlikeKey)
    let blocked = makeWatcher()
    await watchedPaste(blocked, starts: 2, pasted: "Ask Visparize today", takeID: "TAKE-B")
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    #expect(await waitUntil { telemetry.events.contains(.blockedSeen("TAKE-B")) })
    #expect(judge.requests.count == 1 && presenter.offers.isEmpty)
  }

  @Test(
    "a look-alike on weak evidence is held with no judge call and saved by the next strong settle")
  func weakLookAlikeHoldReleases() async {
    await memory.recordJudgeRefusal(Self.firstGarble)
    let watcher = makeWatcher()
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .weak))
    #expect(await waitUntil { watcher.settlesFinished == 1 } && presenter.offers.isEmpty)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(judge.requests.isEmpty)
    #expect(telemetry.events.contains(.added(.newWord, .repeatLookAlike)))
  }

  @Test(
    "a strong settle accepted just before the watch ends still learns after the watch let go of its baseline"
  )
  func acceptedSettleOutlivesTheEnd() async {
    await memory.recordJudgeRefusal(Self.firstGarble)
    let watcher = makeWatcher()
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    observer.fire(.ended(.nextDictationStarted))
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(judge.requests.isEmpty)
  }

  @Test("a witness written after booking, here by another app copy, does not teach that paste")
  func witnessAfterBookingWaitsForTheNextPaste() async {
    judge.answer = { _ in false }
    await memory.recordJudgeRefusal(Self.cenitKey)  // a published, verified memory with an ID
    let watcher = makeWatcher()
    await lookAlikePaste(watcher, starts: 1)
    await LearnMemory(fileURL: memory.fileURL).recordJudgeRefusal(Self.firstGarble)
    await memory.reload()
    #expect(memory.entry(Self.firstGarble) != nil, "this copy sees the witness before the settle")
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    #expect(
      await waitUntil { judge.requests.count == 1 }, "judged: the witness was not in the baseline")
    #expect(await judgedNothingLearned(watcher))
  }

  @Test("a Forget admitted after booking stops the look-alike, even with the witness written again")
  func forgetAfterBooking() async {
    judge.answer = { _ in false }
    await memory.recordJudgeRefusal(Self.firstGarble)
    let watcher = makeWatcher()
    await lookAlikePaste(watcher, starts: 1)
    #expect(await memory.forgetAll())
    await memory.recordJudgeRefusal(Self.firstGarble)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    #expect(await waitUntil { judge.requests.count == 1 }, "judged instead")
    #expect(await judgedNothingLearned(watcher))
  }

  @Test("a witness removed while the save waits: the look-alike is dropped, not held for later")
  func witnessGoneBeforeSaveDrops() async throws {
    await memory.recordUndo(Self.firstGarble)
    await memory.recordUndo(Self.firstGarble)
    let hold = QueueHold()
    library.holdNextAction = hold.wait
    let watcher = makeWatcher()
    defer {
      hold.open()
      withExtendedLifetime(watcher) {}
    }
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    try #require(await waitUntil { hold.isWaiting })
    _ = await memory.removeBlocked(Self.firstGarble)
    hold.open()
    #expect(await savedNothing(watcher))
    #expect(watcher.keptForNextSettle == 0, "dropped, never held again")
  }

  @Test("a witness removed while the save waits is dropped even when the text also moved")
  func witnessGoneAndTextMovedDrops() async throws {
    await memory.recordUndo(Self.firstGarble)
    await memory.recordUndo(Self.firstGarble)
    let hold = QueueHold()
    library.holdNextAction = hold.wait
    let watcher = makeWatcher()
    defer {
      hold.open()
      withExtendedLifetime(watcher) {}
    }
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    try #require(await waitUntil { hold.isWaiting })
    _ = await memory.removeBlocked(Self.firstGarble)
    observer.fire(.changed(region: "Ask  WisprEyes today"))
    hold.open()
    #expect(await savedNothing(watcher))
    #expect(watcher.keptForNextSettle == 0, "dropped, never held again")
  }

  @Test("an unverified read while the save waits keeps the look-alike for the next settle")
  func unverifiedReadKeepsTheHold() async throws {
    await memory.recordJudgeRefusal(Self.firstGarble)
    let hold = QueueHold()
    library.holdNextAction = hold.wait
    let watcher = makeWatcher()
    let dir = memory.fileURL.deletingLastPathComponent()
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
      hold.open()
      withExtendedLifetime(watcher) {}
    }
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    try #require(await waitUntil { hold.isWaiting })
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
    hold.open()
    #expect(await waitUntil { watcher.keptForNextSettle == 1 }, "kept")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    observer.fire(.changed(region: "Ask  WisprEyes today"))
    observer.fire(.settled(region: "Ask  WisprEyes today", evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 }, "the next settle learned it")
    #expect(judge.requests.isEmpty)
  }

  @Test("a look-alike save rejected while Quit closes the memory is dropped, not held")
  func quitDropsTheLookAlike() async throws {
    await memory.recordJudgeRefusal(Self.firstGarble)
    let hold = QueueHold()
    library.holdNextAction = hold.wait
    let watcher = makeWatcher()
    defer {
      memory.reopenAdmission()
      hold.open()
      withExtendedLifetime(watcher) {}
    }
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    try #require(await waitUntil { hold.isWaiting })
    memory.closeAdmission()
    hold.open()
    #expect(await savedNothing(watcher))
    #expect(watcher.keptForNextSettle == 0)
  }

  @Test("Undo of a look-alike learn records one no on the exact saved pair")
  func undoOfALookAlikeLearn() async throws {
    await memory.recordJudgeRefusal(Self.firstGarble)
    let watcher = makeWatcher()
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    let pill = try #require(presenter.offers.first)
    await #expect(coordinator.undoThroughClaim(pillID: pill.id) == .undone)
    #expect(await waitUntil { memory.entry(Self.lookAlikeKey)?.userNos == 1 })
    #expect(memory.entry(Self.firstGarble)?.userNos == 0, "the witness is untouched")
    #expect(telemetry.events.contains(.undone(.added, .undone, .repeatLookAlike, .watching)))
    withExtendedLifetime(watcher) {}
  }

  @Test("an Undo inside a paste does not witness a look-alike fix later in the same paste")
  func sameMomentUndoIsNotAWitness() async throws {
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1, pasted: "Ask Vesperize and Visparize today")
    observer.fire(.settled(region: "Ask WisprEyes and Visparize today", evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    let pill = try #require(presenter.offers.first)
    #expect(await coordinator.undoThroughClaim(pillID: pill.id) == .undone)
    #expect(await waitUntil { memory.entry(Self.firstGarble)?.userNos == 1 })
    observer.fire(.changed(region: "Ask WisprEyes and WisprEyes today"))
    observer.fire(.settled(region: "Ask WisprEyes and WisprEyes today", evidence: .strong))
    #expect(await waitUntil { judge.requests.count == 2 }, "the second fix was judged")
    #expect(judge.requests.last?.candidates.map(\.original) == ["Visparize"])
    #expect(!telemetry.events.contains(.added(.newWord, .repeatLookAlike)))
    withExtendedLifetime(watcher) {}
  }

  @Test(
    "a Forget that failed on disk still stops the look-alike, with the same memory file and witness"
  )
  func failedForgetAfterBooking() async throws {
    judge.answer = { _ in false }
    await memory.recordJudgeRefusal(Self.firstGarble)
    let watcher = makeWatcher()
    await lookAlikePaste(watcher, starts: 1)
    let dir = memory.fileURL.deletingLastPathComponent()
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    let forgot = await memory.forgetAll()
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    try #require(!forgot, "the Forget could not delete the file")
    await memory.reload()
    try #require(
      memory.isVerified && memory.entry(Self.firstGarble) != nil, "same file, witness kept")
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    #expect(await waitUntil { judge.requests.count == 1 }, "judged instead")
    #expect(await judgedNothingLearned(watcher))
  }

  @Test("a Forget admitted while the settle waits for its read stops the look-alike")
  func forgetDuringTheSettleRead() async throws {
    judge.answer = { _ in false }
    await memory.recordJudgeRefusal(Self.firstGarble)
    let watcher = makeWatcher()
    await lookAlikePaste(watcher, starts: 1)
    let hold = WorkerHold()
    memory.afterCommitForTesting = { hold.park() }
    defer { hold.open() }
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    try await BoundedWait.until(hold.reached)
    memory.afterCommitForTesting = nil
    let forget = memory.admitForgetAll()
    hold.open()
    #expect(await forget.result())
    #expect(await judgedNothingLearned(watcher))
    withExtendedLifetime(watcher) {}
  }

  @Test(
    "a Quit during the save's read, then a denied Quit, drops the look-alike instead of holding it")
  func quitThenReopenDuringTheSaveDrops() async throws {
    await memory.recordJudgeRefusal(Self.firstGarble)
    let queue = QueueHold()
    library.holdNextAction = queue.wait
    let worker = WorkerHold()
    let watcher = makeWatcher()
    defer {
      memory.reopenAdmission()
      worker.open()
      queue.open()
      withExtendedLifetime(watcher) {}
    }
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    try #require(await waitUntil { queue.isWaiting })
    let parked = BoundedWait.Signal()
    memory.onWaiterParkedForTesting = { parked.fire() }
    memory.afterCommitForTesting = { worker.park() }
    queue.open()
    try await BoundedWait.until(worker.reached)
    try await BoundedWait.until(parked)
    memory.afterCommitForTesting = nil
    memory.onWaiterParkedForTesting = nil
    // Quit releases the save's wait; a denied Quit reopens before the save task runs again.
    memory.closeAdmission()
    memory.releaseWaiters()
    memory.reopenAdmission()
    worker.open()
    #expect(await savedNothing(watcher))
    #expect(watcher.keptForNextSettle == 0, "dropped, never held again")
  }

  @Test(
    "a look-alike kept until the end is replayed only while its witness lasts",
    arguments: [false, true])
  func endReplayRechecksTheWitness(removeWitness: Bool) async throws {
    await memory.recordUndo(Self.firstGarble)
    await memory.recordUndo(Self.firstGarble)
    let hold = QueueHold()
    library.holdNextAction = hold.wait
    let watcher = makeWatcher()
    defer {
      hold.open()
      withExtendedLifetime(watcher) {}
    }
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    try #require(await waitUntil { hold.isWaiting })
    observer.fire(.changed(region: "Ask  WisprEyes today"))
    observer.fire(.settled(region: "Ask  WisprEyes today", evidence: .strong))
    observer.fire(.ended(.focusChanged))
    try #require(await waitUntil { endedRows == 1 }, "both settles were handled")
    // The first save is kept (its text moved); the end replay's save is parked next, and the
    // witness is removed only then.
    let replayHold = QueueHold()
    library.holdNextAction = replayHold.wait
    defer { replayHold.open() }
    hold.open()
    try #require(await waitUntil { replayHold.isWaiting }, "the replay's save started")
    #expect(watcher.keptForNextSettle == 1)
    if removeWitness { _ = await memory.removeBlocked(Self.firstGarble) }
    replayHold.open()
    if removeWitness {
      #expect(await savedNothing(watcher, saves: 2), "the replay ran and dropped it")
    } else {
      #expect(await waitUntil { presenter.offers.count == 1 }, "the replay learned it")
      #expect(judge.requests.isEmpty)
    }
  }

  @Test(
    "the watch lets go of its booking copy at the end, at toggle-off, and when a held look-alike cannot be replayed"
  )
  func baselineIsReleased() async throws {
    await memory.recordJudgeRefusal(Self.firstGarble)
    let ended = makeWatcher()
    await lookAlikePaste(ended, starts: 1)
    #expect(ended.retainsWitnessBaseline)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { !ended.isWatching })
    #expect(!ended.retainsWitnessBaseline)

    let toggled = makeWatcher()
    await watchedPaste(toggled, starts: 2, pasted: "Ask Vasparize today", takeID: "TAKE-T")
    #expect(toggled.retainsWitnessBaseline)
    toggled.learnFromEditsChanged(isOn: false)
    #expect(!toggled.retainsWitnessBaseline)

    let held = makeWatcher()
    await watchedPaste(held, starts: 3, pasted: "Ask Vasparize today", takeID: "TAKE-H")
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .weak))
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { !held.isWatching })
    #expect(await waitUntil { !held.retainsWitnessBaseline }, "the weak hold was dropped")
    #expect(presenter.offers.count == 1, "nothing more learned")
  }

  enum ReplayExit: CaseIterable, Sendable { case ineligibleEnd, failedRefresh }

  @Test(
    "a held look-alike is dropped when the end replay cannot run: an end that forbids replay, or a failed final read",
    arguments: ReplayExit.allCases)
  func heldLookAlikeDroppedWhenReplayCannotRun(exit: ReplayExit) async throws {
    await memory.recordUndo(Self.firstGarble)
    await memory.recordUndo(Self.firstGarble)
    let hold = QueueHold()
    library.holdNextAction = hold.wait
    let watcher = makeWatcher()
    let dir = memory.fileURL.deletingLastPathComponent()
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
      hold.open()
      withExtendedLifetime(watcher) {}
    }
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    try #require(await waitUntil { hold.isWaiting })
    // A valid strong replay snapshot: the last strong settle saw the final text.
    observer.fire(.changed(region: "Ask  WisprEyes today"))
    observer.fire(.settled(region: "Ask  WisprEyes today", evidence: .strong))
    observer.fire(.ended(exit == .ineligibleEnd ? .permissionLost : .focusChanged))
    try #require(await waitUntil { endedRows == 1 }, "both settles were handled")
    if exit == .failedRefresh {
      try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
    }
    hold.open()
    try #require(
      await waitUntil { watcher.keptForNextSettle == 1 }, "the first learn was kept for the end")
    #expect(await waitUntil { !watcher.retainsWitnessBaseline }, "the hold was dropped")
    #expect(presenter.offers.isEmpty)
  }

  @Test(
    "a Forget admitted while the save waits for its read stops the look-alike, with the same memory file and witness"
  )
  func forgetDuringTheSaveRead() async throws {
    await memory.recordJudgeRefusal(Self.firstGarble)
    let queue = QueueHold()
    library.holdNextAction = queue.wait
    let worker = WorkerHold()
    let watcher = makeWatcher()
    let dir = memory.fileURL.deletingLastPathComponent()
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
      worker.open()
      queue.open()
      withExtendedLifetime(watcher) {}
    }
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    try #require(await waitUntil { queue.isWaiting })
    memory.afterCommitForTesting = { worker.park() }
    queue.open()
    try await BoundedWait.until(worker.reached)
    memory.afterCommitForTesting = nil
    // The Forget is admitted behind the save's read and fails on disk, so the file and the
    // witness stay: only the Forget count tells the save to stop.
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    let forget = memory.admitForgetAll()
    worker.open()
    #expect(await forget.result() == false)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    #expect(await savedNothing(watcher))
    #expect(watcher.keptForNextSettle == 0, "dropped, never held again")
    await memory.reload()
    #expect(memory.entry(Self.firstGarble) != nil, "the witness is still there")
  }

  @Test(
    "a Forget admitted while the save's final read fails drops the look-alike instead of holding it"
  )
  func forgetWithAFailedSaveRead() async throws {
    await memory.recordJudgeRefusal(Self.firstGarble)
    let queue = QueueHold()
    library.holdNextAction = queue.wait
    let worker = WorkerHold()
    let watcher = makeWatcher()
    let dir = memory.fileURL.deletingLastPathComponent()
    defer {
      try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
      worker.open()
      queue.open()
      withExtendedLifetime(watcher) {}
    }
    await lookAlikePaste(watcher, starts: 1)
    observer.fire(.settled(region: Self.lookAlikeFixed, evidence: .strong))
    try #require(await waitUntil { queue.isWaiting })
    memory.afterCommitForTesting = { worker.park() }
    queue.open()
    try await BoundedWait.until(worker.reached)
    memory.afterCommitForTesting = nil
    // The save's read fails, so the save is rejected without asking again; a Forget is admitted
    // behind it.
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
    let forget = memory.admitForgetAll()
    worker.open()
    #expect(await savedNothing(watcher))
    #expect(watcher.keptForNextSettle == 0, "dropped, never held again")
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    _ = await forget.result()
  }

  @Test(
    "a capture that ends before observation, or a paste with no capture, lets go of the booking copy"
  )
  func captureEndReleasesTheBaseline() async {
    await memory.recordJudgeRefusal(Self.firstGarble)
    edits.outcomes = [.ended(.dictatedTextNotFound)]
    let notFound = makeWatcher()
    notFound.pasteCompleted(paste("Ask Visparize today"))
    #expect(notFound.retainsWitnessBaseline, "control: booked with a baseline")
    #expect(await waitUntil { endedRows == 1 })
    #expect(!notFound.retainsWitnessBaseline)

    let unsupported = makeWatcher()
    unsupported.pasteCompleted(
      PasteCompletionEvent(
        pastedText: "Ask Visparize today", destinationBundleID: "com.apple.Notes", language: "en",
        editCapture: nil, takeID: nil))
    #expect(unsupported.retainsWitnessBaseline, "control: booked with a baseline")
    #expect(await waitUntil { endedRows == 2 })
    #expect(!unsupported.retainsWitnessBaseline)
  }

  // MARK: A kept correction when no settle follows the end (#5157)

  /// S1 (a strong repeat) has its learn held at the start of its dictionary command; the user
  /// edits, S2 (strong) settles the final text and skips the pair S1 still reserves, and
  /// observation ends with no settle left to follow.
  private func endedWhileFirstLearnWaits() async throws -> (
    watcher: ObservedCorrectionWatcher, hold: QueueHold
  ) {
    await memory.recordJudgeRefusal(Self.cenitKey)
    let hold = QueueHold()
    library.holdNextAction = hold.wait
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1)
    do {
      observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
      try #require(await waitUntil { hold.isWaiting })
      observer.fire(.changed(region: "Ask  CENIT today"))
      observer.fire(.settled(region: "Ask  CENIT today", evidence: .strong))
      observer.fire(.ended(.focusChanged))
      try #require(await waitUntil { endedRows == 1 }, "both settles were handled")
    } catch {
      hold.open()
      throw error
    }
    return (watcher, hold)
  }

  @Test(
    "#5157: a correction kept after the observation ended is learned once from the last strong settle"
  )
  func keptAfterEndIsLearnedOnce() async throws {
    let (watcher, hold) = try await endedWhileFirstLearnWaits()
    hold.open()
    #expect(await waitUntil { presenter.offers.count == 1 }, "the kept correction was learned")
    #expect(library.saves.count == 1 && judge.requests.isEmpty)
    withExtendedLifetime(watcher) {}
  }

  enum EndReleaseForgetTiming: CaseIterable, Sendable {
    case never, beforeEnd, queuedSave
  }

  @Test(
    "#5157: a judged correction kept just before the observation ended is learned at the end, unless forgotten",
    arguments: EndReleaseForgetTiming.allCases)
  func keptJustBeforeEndIsLearned(forget: EndReleaseForgetTiming) async throws {
    let hold = QueueHold()
    let replayHold = QueueHold()
    library.holdNextAction = hold.wait
    let watcher = makeWatcher()
    defer {
      watcher.learnFromEditsChanged(isOn: false)
      hold.open()
      replayHold.open()
      judge.release()
      withExtendedLifetime(watcher) {}
    }
    await watchedPaste(watcher, starts: 1, pasted: "Ask senate and sarah today")
    observer.fire(.settled(region: "Ask CENIT and sarah today", evidence: .strong))
    try #require(await waitUntil { hold.isWaiting })
    // S2's judge request (the Saira fix) shows S2 ran its release before it.
    judge.holdAnswers = true
    observer.fire(.changed(region: "Ask CENIT and Saira today"))
    observer.fire(.settled(region: "Ask CENIT and Saira today", evidence: .strong))
    try #require(await waitUntil { judge.requests.count == 2 })
    #expect(judge.requests.last?.candidates.map(\.original) == ["sarah"])
    hold.open()
    try #require(
      await waitUntil { watcher.keptForNextSettle == 1 }, "S1's learn was rejected and kept")
    if forget == .beforeEnd { try #require(await memory.admitForgetAll().result()) }
    if forget == .queuedSave { library.holdNextAction = replayHold.wait }
    observer.fire(.ended(.focusChanged))
    if forget == .queuedSave {
      // The replay's save waits at the start of its dictionary command when Forget arrives.
      try #require(await waitUntil { replayHold.isWaiting })
      try #require(await memory.admitForgetAll().result())
      replayHold.open()
      try #require(
        await waitUntil { library.finishedPerforms == 2 }, "the replay's command finished")
    }
    if forget == .never {
      #expect(
        await waitUntil { presenter.offers.count == 1 },
        "the kept correction was learned at the end")
      #expect(library.saves.map(\.1) == ["senate"])
    } else {
      let expectedCommands = forget == .beforeEnd ? 1 : 2
      let unexpected = await waitUntil(deadlineMs: 400) {
        library.performs > expectedCommands || !library.saves.isEmpty
      }
      #expect(!unexpected, "nothing saved after a Forget")
      #expect(library.performs == expectedCommands)
    }
  }

  @Test(
    "#5157: an edit after the last strong settle, or an end that could not read the box, blocks the release",
    arguments: [false, true])
  func endReleaseNeedsTheSettledTextToBeFinal(unreadableEnd: Bool) async throws {
    await memory.recordJudgeRefusal(Self.cenitKey)
    let hold = QueueHold()
    library.holdNextAction = hold.wait
    let watcher = makeWatcher()
    defer {
      hold.open()
      withExtendedLifetime(watcher) {}
    }
    await watchedPaste(watcher, starts: 1)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    try #require(await waitUntil { hold.isWaiting })
    observer.fire(.changed(region: "Ask  CENIT today"))
    observer.fire(.settled(region: "Ask  CENIT today", evidence: .strong))
    // The user undoes the fix and leaves before that edit settles; or the box stops answering.
    if !unreadableEnd { observer.fire(.changed(region: "Ask  senate today")) }
    observer.fire(.ended(unreadableEnd ? .permissionLost : .focusChanged))
    try #require(await waitUntil { endedRows == 1 })
    hold.open()
    try #require(await waitUntil { watcher.keptForNextSettle == 1 })
    let learned = await waitUntil(deadlineMs: 400) { presenter.offers.count > 0 }
    #expect(!learned && library.saves.isEmpty)
  }

  @Test(
    "#5157: after the end a kept correction is released once; refused again, it is dropped (no loop)"
  )
  func endReleaseRunsOncePerPair() async throws {
    let (watcher, hold) = try await endedWhileFirstLearnWaits()
    defer { withExtendedLifetime(watcher) {} }
    library.refuseActions = true
    hold.open()
    #expect(await waitUntil { library.performs == 2 }, "S1's learn, then one release after the end")
    let more = await waitUntil(deadlineMs: 400) { library.performs > 2 }
    #expect(!more && watcher.keptForNextSettle == 1 && presenter.offers.isEmpty)
  }

  @Test("#5157: turning learning off cancels an already queued after-end save")
  func endReleaseAfterCancellationLearnsNothing() async throws {
    let (watcher, hold) = try await endedWhileFirstLearnWaits()
    let replayHold = QueueHold()
    defer {
      replayHold.open()
      withExtendedLifetime(watcher) {}
    }
    library.holdNextAction = replayHold.wait
    hold.open()
    try #require(await waitUntil { replayHold.isWaiting })
    knobs.toggle = false
    watcher.learnFromEditsChanged(isOn: false)
    knobs.toggle = true
    replayHold.open()
    try #require(await waitUntil { library.finishedPerforms == 2 })
    #expect(library.saves.isEmpty && presenter.offers.isEmpty)
  }

  @Test(
    "a watch cancelled by toggle-off stays cancelled for its held settle after learning is on again and a new paste took the watch (#4930 phase 6)"
  )
  func cancellationStaysWithTheSettlesWatch() async throws {
    let (watcher, hold) = try await heldStrongSettle()
    knobs.toggle = false
    watcher.learnFromEditsChanged(isOn: false)
    knobs.toggle = true
    await watchedPaste(watcher, starts: 2)
    observer.fire(.ended(.focusChanged))
    hold.open()
    #expect(await waitUntil { endedRows == 1 }, "the new watch's end row follows the held settle")
    // A refusal admitted by the settle would be ahead of this read in the memory's order.
    _ = await memory.admitRefresh().result()
    #expect(memory.entry(Self.cenitKey) == nil, "the cancelled watch's refusal was not written")
  }

  @Test("a repeated lowercase rewrite is never learned by repeat: it is judged again as today")
  func lowercaseRepeatIsStillJudged() async {
    judge.answer = { _ in false }
    let first = makeWatcher()
    await watchedPaste(first, starts: 1, pasted: "I got the file")
    observer.fire(.settled(region: "I received the file", evidence: .strong))
    #expect(
      await waitUntil {
        memory.isRepeat(CorrectionPairKey.make(original: "got", corrected: "received"))
      })
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { !first.isWatching })

    let second = makeWatcher()
    await watchedPaste(second, starts: 2, pasted: "I got the file")
    observer.fire(.settled(region: "I received the file", evidence: .strong))
    #expect(await waitUntil { judge.requests.count == 2 }, "judged again")
    #expect(presenter.offers.isEmpty && library.saves.isEmpty)
  }

  @Test(
    "a repeat on weak evidence is held with no judge call and saved by the next strong settle as via=repeat"
  )
  func weakRepeatIsHeldThenSaved() async {
    await memory.recordJudgeRefusal(Self.cenitKey)
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .weak))
    await Task.yield()
    #expect(presenter.offers.isEmpty && judge.requests.isEmpty)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(judge.requests.isEmpty)
    #expect(telemetry.events.contains(.added(.newWord, .repeat)))
  }

  @Test(
    "at release a held repeat is rechecked: retyped in lowercase it is not saved, and a pair blocked meanwhile is dropped and counted"
  )
  func heldRepeatRechecksAtRelease() async {
    await memory.recordJudgeRefusal(Self.cenitKey)
    let casing = makeWatcher()
    await watchedPaste(casing, starts: 1)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .weak))
    await Task.yield()
    observer.fire(.changed(region: "Ask cenit today"))
    observer.fire(.settled(region: "Ask cenit today", evidence: .strong))
    let rows = endedRows
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { endedRows > rows })
    #expect(presenter.offers.isEmpty && library.saves.isEmpty && judge.requests.isEmpty)
    #expect(await waitUntil { !casing.isWatching })

    let blocked = makeWatcher()
    await watchedPaste(blocked, starts: 2, takeID: "TAKE-B")
    observer.fire(.settled(region: "Ask CENIT today", evidence: .weak))
    await Task.yield()
    await memory.recordUndo(Self.cenitKey)
    await memory.recordUndo(Self.cenitKey)
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    #expect(await waitUntil { telemetry.events.contains(.blockedSeen("TAKE-B")) })
    #expect(presenter.offers.isEmpty && library.saves.isEmpty)
  }

  @Test(
    "after two settled bursts an ordinary fix is not judged, but a repeat in the third burst is still learned"
  )
  func repeatAfterTwoBursts() async {
    // Two punctuation-only bursts use the judge budget's two snapshots.
    let ordinary = makeWatcher()
    await watchedPaste(ordinary, starts: 1)
    observer.fire(.settled(region: "Ask senate today.", evidence: .strong))
    observer.fire(.settled(region: "Ask senate, today.", evidence: .strong))
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { !ordinary.isWatching })
    // The row follows all three settles, so they were handled when it is out.
    #expect(
      await waitUntil { telemetry.events.last == .observationEnded(.focusChanged, 2, .native) })
    #expect(judge.requests.isEmpty && presenter.offers.isEmpty, "not a repeat: not judged")

    await memory.recordJudgeRefusal(Self.cenitKey)
    let repeated = makeWatcher()
    await watchedPaste(repeated, starts: 2)
    observer.fire(.settled(region: "Ask senate today.", evidence: .strong))
    observer.fire(.settled(region: "Ask senate, today.", evidence: .strong))
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(judge.requests.isEmpty)
  }

  @Test("a repeat arriving after both judge calls were spent is still learned")
  func repeatAfterTwoJudgeCalls() async {
    await memory.recordJudgeRefusal(Self.cenitKey)
    judge.answer = { _ in false }
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1, pasted: "Ask sarah about the invoice and senate")
    observer.fire(.settled(region: "Ask Saira about the invoice and senate", evidence: .strong))
    #expect(await waitUntil { judge.requests.count == 1 })
    observer.fire(
      .settled(region: "Ask Saira about the invoyce and senate", evidence: .strong))
    #expect(await waitUntil { judge.requests.count == 2 })
    observer.fire(.settled(region: "Ask Saira about the invoyce and CENIT", evidence: .strong))
    #expect(await waitUntil { presenter.offers.count == 1 })
    #expect(judge.requests.count == 2)
    #expect(presenter.offers.first?.canonical == "CENIT")
  }

  @Test(
    "a blocked pair is filtered out and counted once per paste with its take, never judged"
  )
  func blockedPairCountedOncePerPaste() async {
    await memory.recordUndo(Self.cenitKey)
    await memory.recordUndo(Self.cenitKey)
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1, takeID: "TAKE-1")
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    // A second, different snapshot holding the same pair (an extra space).
    observer.fire(.settled(region: "Ask  CENIT today", evidence: .strong))
    #expect(await waitUntil { telemetry.events.contains(.blockedSeen("TAKE-1")) })
    let rows = endedRows
    observer.fire(.ended(.focusChanged))
    #expect(await waitUntil { endedRows > rows })
    #expect(telemetry.events.filter { $0 == .blockedSeen("TAKE-1") }.count == 1)
    #expect(judge.requests.isEmpty && presenter.offers.isEmpty)
  }

  @Test(
    "a judge answer that lands after the pair was blocked and the watch ended is refused and counted with the original take"
  )
  func lateAnswerForABlockedPair() async {
    judge.holdAnswers = true
    let watcher = makeWatcher()
    await watchedPaste(watcher, starts: 1, takeID: "TAKE-L")
    observer.fire(.settled(region: "Ask CENIT today", evidence: .strong))
    #expect(await waitUntil { judge.requests.count == 1 })
    observer.fire(.ended(.focusChanged))
    await memory.recordUndo(Self.cenitKey)
    await memory.recordUndo(Self.cenitKey)
    judge.release()
    #expect(await waitUntil { telemetry.events.contains(.blockedSeen("TAKE-L")) })
    #expect(presenter.offers.isEmpty && library.saves.isEmpty)
  }

  @Test(
    "toggle off mid-watch stops capture at the next event; the context excerpt never splits a grapheme at 600 units"
  )
  func toggleOffMidWatchAndExcerpt() async {
    let watcher = makeWatcher()
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))
    ]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    knobs.toggle = false
    observer.fire(.settled(region: "Ask Saira today"))
    #expect(observer.stops == 1 && watcher.isWatching == false && watcher.toggledOffMidWatch == 1)
    #expect(telemetry.events.last == .skipped(.toggleOff), "counted, not dropped from the funnel")
    #expect(judge.requests.isEmpty)

    let flags = String(repeating: "🇩🇪", count: 200)  // 4 UTF-16 units each
    let excerpt = ObservedCorrectionWatcher.contextExcerpt(flags)
    #expect(excerpt.utf16.count == 600 && excerpt.count == 150)
    let odd = String(repeating: "x", count: 599) + "🇩🇪"
    #expect(ObservedCorrectionWatcher.contextExcerpt(odd).utf16.count == 599)
    // A long region is centred on the candidate, backed up to a word boundary,
    // so a fix at the END of a paragraph reaches the judge with its sentence.
    let filler = String(repeating: "word ", count: 300)  // 1,500 units
    let long = filler + "please ask Saira about the invoices today"
    // "Saira" is token 302 (300 fillers, "please", "ask").
    let centred = ObservedCorrectionWatcher.contextExcerpt(long, focusTokens: 302..<303)
    #expect(centred.utf16.count <= 600 && centred.contains("ask Saira about the invoices today"))
    #expect(centred.hasPrefix("word "), "starts on a word boundary")
    #expect(
      centred.hasSuffix("today"), "the end of the text is kept when the window is clamped there")
    #expect(
      ObservedCorrectionWatcher.contextExcerpt(long, focusTokens: 900..<901).hasPrefix("word word"),
      "no such token: the prefix")
    #expect(
      ObservedCorrectionWatcher.contextExcerpt(long).hasPrefix("word word"), "no focus: the prefix")
    let early = "ask Saira today " + filler
    #expect(
      ObservedCorrectionWatcher.contextExcerpt(early, focusTokens: 1..<2).hasPrefix(
        "ask Saira today"))
    // tokenSpan counts the way the aligner splits: any whitespace, runs collapsed.
    let spaced = "a  b\tc\nd"
    let span = ObservedCorrectionWatcher.tokenSpan(2..<4, in: spaced)
    #expect(span.map { String(spaced[$0]) } == "c\nd")
    #expect(ObservedCorrectionWatcher.tokenSpan(4..<5, in: spaced) == nil)
  }

  @Test(
    "two eligible edits more than a judge window apart are judged in TWO requests, each with its own sentence; two inside one window share a request"
  )
  func distantCandidatesGetTheirOwnWindow() async throws {
    let watcher = makeWatcher()
    let filler = String(repeating: "word ", count: 300)  // 1,500 units, over two windows
    let pasted = "ask sara today " + filler + "call sarah tonight"
    let edited = "ask Saira today " + filler + "call Saira tonight"
    edits.outcomes = [.captured(ObserverFake.target(pasted: pasted, pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.changed(region: edited))
    observer.fire(.settled(region: edited))
    #expect(await waitUntil { judge.requests.count == 2 })
    // The two requests are asked from two tasks; the judge records them in
    // completion order, so find each by its candidate rather than by position.
    let first = try #require(judge.requests.first { $0.candidates.map(\.original) == ["sara"] })
    let second = try #require(judge.requests.first { $0.candidates.map(\.original) == ["sarah"] })
    #expect(first.context.contains("ask sara today"))
    #expect(second.context.contains("call sarah tonight"))
    #expect(!first.context.contains("sarah") && !second.context.contains("sara today"))
    #expect(
      await waitUntil { learnedSaira()?.learnedAliases.count == 2 },
      "both sound-alikes landed on Saira")

    // Control: two edits inside one window share one request.
    let watcher2 = makeWatcher()
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "ask jon today and call tomm tonight", pastedAtMs: 0))
    ]
    watcher2.pasteCompleted(paste("ask jon today and call tomm tonight"))
    #expect(await waitUntil { observer.starts == 2 })
    observer.fire(.settled(region: "ask John today and call Tom tonight"))
    #expect(await waitUntil { judge.requests.count == 3 })
    #expect(judge.requests.last?.candidates.map(\.original) == ["jon", "tomm"])
  }

  @Test(
    "windowGroups: the anchor always owns its window; runs inside join it; the rest anchor the next"
  )
  func windowGroupsPartition() {
    let filler = String(repeating: "word ", count: 300)
    let pasted = "ask sara today " + filler + "call sarah tonight"
    let edited = "ask Saira today " + filler + "call Saira tonight"
    let runs = EditAlignment.align(pasted: pasted, edited: edited).runs
    let inputs = CorrectionCandidateFilter.Inputs(
      userWords: [], packTerms: [])
    let filtered = CorrectionCandidateFilter.filter(runs: runs, inputs: inputs)
    let groups = ObservedCorrectionWatcher.windowGroups(filtered, in: pasted)
    #expect(groups.map { $0.map(\.run.coreOriginal) } == [["sara"], ["sarah"]])
    let near = CorrectionCandidateFilter.filter(
      runs: EditAlignment.align(
        pasted: "ask sara and call sarah", edited: "ask Saira and call Saira"
      ).runs,
      inputs: inputs)
    #expect(ObservedCorrectionWatcher.windowGroups(near, in: "ask sara and call sarah").count == 1)

    // The anchor is the run `prepare` puts first (a capitalised replacement
    // outranks a lowercase one in source order), so the group's window is the
    // request's window: "sarah -> Saira" far away anchors group 1 and "jon ->
    // john" (lowercase) anchors group 2, and every request's candidates sit
    // inside its own context.
    let mixed = "ask jon today " + filler + "call sarah tonight"
    let mixedRuns = CorrectionCandidateFilter.filter(
      runs: EditAlignment.align(
        pasted: mixed, edited: "ask john today " + filler + "call Saira tonight"
      ).runs,
      inputs: inputs)
    let mixedGroups = ObservedCorrectionWatcher.windowGroups(mixedRuns, in: mixed)
    #expect(mixedGroups.map { $0.map(\.run.coreOriginal) } == [["sarah"], ["jon"]])
    for group in mixedGroups {
      let prepared = CorrectionCandidateFilter.prepare(group)
      let anchor = prepared.byID[prepared.candidates[0].id]!
      let window = ObservedCorrectionWatcher.excerptWindow(
        mixed, focusTokens: anchor.run.originalRange)
      for f in group {
        let span = ObservedCorrectionWatcher.tokenSpan(f.run.originalRange, in: mixed)!
        #expect(span.lowerBound >= window.lowerBound && span.upperBound <= window.upperBound)
      }
    }

    // The same pair twice, far apart, is one candidate in one group.
    let twice = "ask sarah today " + filler + "call sarah tonight"
    let twiceRuns = CorrectionCandidateFilter.filter(
      runs: EditAlignment.align(
        pasted: twice, edited: "ask Saira today " + filler + "call Saira tonight"
      ).runs,
      inputs: inputs)
    #expect(twiceRuns.count == 2)
    let twiceGroups = ObservedCorrectionWatcher.windowGroups(twiceRuns, in: twice)
    #expect(twiceGroups.map { $0.map(\.run.coreOriginal) } == [["sarah"]])
  }

  @Test(
    "a long region's judge context is centred on a PREPARED candidate, not on an earlier run the filter dropped"
  )
  func contextCentredOnAPreparedCandidate() async throws {
    // The first edit is a pair the word already covers (the filter drops it
    // before the judge); the second, 1,500 units later, is the candidate.
    library.userWords = [CustomWord(id: saira.id, canonical: "Saira", aliases: ["sara"])]
    let watcher = makeWatcher()
    let filler = String(repeating: "word ", count: 300)
    let pasted = "ask sara today " + filler + "call sarah tonight"
    let edited = "ask Saira today " + filler + "call Saira tonight"
    edits.outcomes = [.captured(ObserverFake.target(pasted: pasted, pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.changed(region: edited))
    observer.fire(.settled(region: edited))
    #expect(await waitUntil { !judge.requests.isEmpty })
    let request = try #require(judge.requests.first)
    #expect(request.candidates.map(\.original) == ["sarah"])
    #expect(
      request.context.contains("call sarah tonight"),
      "the judge sees the PASTED sentence around the candidate: its `Sentence:` contract")
    #expect(
      !request.context.contains("Saira"),
      "the edited spelling reaches the judge only inside the `Edit:` pair, never in the sentence")
    #expect(request.context.utf16.count <= CorrectionJudgeRequest.maxContextUTF16)
    // The candidate pair is the one saved.
    #expect(await waitUntil { learnedSaira()?.learnedAliases == ["sarah"] })
    #expect(learnedSaira()?.aliases == ["sara", "sarah"])
  }

  @Test(
    "a burst the observer flushes right before textbox_emptied (a fix typed and SENT) is still judged and saved: an ENDED watch answers, only a cancelled or superseded one drops"
  )
  func flushedBurstBeforeEndStillSaves() async throws {
    let watcher = makeWatcher()
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste())
    #expect(await waitUntil { observer.starts == 1 })
    // The observer's `end(.textboxEmptied)` flush: `.settled` then `.ended`, back to back.
    observer.fire(.changed(region: "Ask Saira today"))
    observer.fire(.settled(region: "Ask Saira today"))
    observer.fire(.ended(.textboxEmptied))
    #expect(watcher.isWatching == false)
    #expect(await waitUntil { learnedSaira()?.learnedAliases == ["sarah"] })
    #expect(presenter.offers.first?.canonical == "Saira")
    #expect(telemetry.events.contains(.observationEnded(.textboxEmptied, 1, .native)))
  }

  @Test(
    "a recognised browser destination is counted as `browser`; another Electron host as `manual_accessibility`; the rest `native`"
  )
  func appClass() async {
    let watcher = makeWatcher()
    knobs.frontmost = ActiveApplication(pid: 42, bundleID: "com.google.Chrome", isFocusOwner: false)
    edits.outcomes = [.captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0))]
    watcher.pasteCompleted(paste(bundle: "com.google.Chrome"))
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.ended(.focusChanged))
    #expect(telemetry.events.last == .observationEnded(.focusChanged, 0, .browser))
  }

  @Test("#3106 extraction: a non-browser manual host is manual_accessibility, a native host native")
  func appClassManualAndNative() async {
    let slack = makeWatcher()
    knobs.frontmost = ActiveApplication(
      pid: 42, bundleID: "com.tinyspeck.slackmacgap", isFocusOwner: false)
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0, manual: true))
    ]
    slack.pasteCompleted(paste(bundle: "com.tinyspeck.slackmacgap"))
    #expect(await waitUntil { observer.starts == 1 })
    observer.fire(.ended(.focusChanged))
    #expect(telemetry.events.last == .observationEnded(.focusChanged, 0, .manualAccessibility))

    let textEdit = makeWatcher()
    knobs.frontmost = ActiveApplication(
      pid: 42, bundleID: "com.apple.TextEdit", isFocusOwner: false)
    edits.outcomes = [
      .captured(ObserverFake.target(pasted: "Ask sarah today", pastedAtMs: 0, manual: false))
    ]
    textEdit.pasteCompleted(paste(bundle: "com.apple.TextEdit"))
    #expect(await waitUntil { observer.starts == 2 })
    observer.fire(.ended(.focusChanged))
    #expect(telemetry.events.last == .observationEnded(.focusChanged, 0, .native))
  }

  @Test("#3106 extraction: a take that never captured a target keeps the .other sentinel")
  func appClassUncapturedIsOther() async {
    let watcher = makeWatcher()
    knobs.frontmost = ActiveApplication(pid: 42, bundleID: "com.google.Chrome", isFocusOwner: false)
    edits.outcomes = [.ended(.captureUnsupported)]
    watcher.pasteCompleted(paste(bundle: "com.google.Chrome"))
    #expect(
      await waitUntil {
        telemetry.events.contains { event in
          if case .observationEnded(_, _, let appClass) = event { return appClass == .other }
          return false
        }
      })
    #expect(observer.starts == 0, "never captured, never observed")
  }
}
