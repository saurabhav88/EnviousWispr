@preconcurrency import AVFoundation
import EnviousWisprServices
import Foundation
import Testing

#if DEBUG

  /// #4532 Smart Grant. When this fails, a returning user whose Accessibility switch shows on but
  /// no longer works presses Grant and nothing happens, so the dictation key stays dead.
  @Suite("Accessibility Smart Grant (#4532)", .tags(.productOutcome), .serialized)
  @MainActor
  struct AccessibilitySmartGrantTests {
    typealias Outcome = PermissionsService.AccessibilitySelfHeal.Outcome

    /// The fake Accessibility switch. The service reads it on a background queue, so it is locked.
    final class AXSwitch: @unchecked Sendable {
      private let lock = NSLock()
      private var storedTrusted = false
      private var storedReads = 0
      private var storedMainThreadReads = 0
      private var gate: DispatchSemaphore?
      private var entered: BoundedWait.Signal?
      /// Holds every read on its background queue until `release()`, for a read that is pending.
      /// `entered` fires when a read is held.
      func hold(entered: BoundedWait.Signal? = nil) {
        lock.withLock {
          gate = DispatchSemaphore(value: 0)
          self.entered = entered
        }
      }
      func release() {
        let held: DispatchSemaphore? = lock.withLock {
          defer { gate = nil }
          return gate
        }
        for _ in 0..<16 { held?.signal() }  // every read waiting on this hold goes on
      }
      var trusted: Bool {
        get { lock.withLock { storedTrusted } }
        set { lock.withLock { storedTrusted = newValue } }
      }
      var reads: Int { lock.withLock { storedReads } }
      /// Reads made on the main thread, where a stalled Accessibility read freezes the app (#4973).
      var mainThreadReads: Int { lock.withLock { storedMainThreadReads } }
      func read() -> Bool {
        let onMain = Thread.isMainThread
        let (held, signal) = lock.withLock { (gate, entered) }
        if let held {
          signal?.fire()
          _ = held.wait(timeout: .now() + 5)
        }
        return lock.withLock {
          storedReads += 1
          if onMain { storedMainThreadReads += 1 }
          return storedTrusted
        }
      }
    }

    /// Fakes every system effect and counts it; `wait` parks on any counter with a deadline.
    @MainActor
    final class Harness {
      let ax = AXSwitch()
      var trusted: Bool {
        get { ax.trusted }
        set { ax.trusted = newValue }
      }
      var reads: Int { ax.reads }
      var grantOnPrompt = false
      var outcome: Outcome = .reset
      var prompts = 0, paneOpens = 0
      /// Prompts whose main-actor turn has ended: below `prompts` while a prompt's turn still runs.
      var promptTurnsEnded = 0
      var onPaneOpen: (() -> Void)?
      var onPrompt: (() -> Void)?
      /// Runs inside the fake reset, before it answers.
      var onReset: (@MainActor () async -> Void)?
      var resets: [String] = []
      /// When set, prompt N answers `promptAnswers[N - 1]` (false past the end), fixed before Grant.
      var promptAnswers: [Bool]?
      var reports: [(status: String, healID: String)] = []
      private var waiters = CountWaiters("smart-grant")
      private var watched: (() -> Int)?
      let suite = "ew-test-4532-\(UUID().uuidString)"
      var clock = Date(timeIntervalSince1970: 2_000_000_000)
      lazy var flags: UserDefaults = TestDefaults.suite(suite)!

      /// `microphone` nil reads the live status (the default); set it to pin the monitor's exit.
      /// The service starts from `trusted` as already read, as the app does after its launch read.
      func service(
        onboarded: Bool = true, poll: UInt64 = 60_000_000_000,
        microphone: AVAuthorizationStatus? = nil
      ) -> PermissionsService {
        let outcome = outcome
        let ax = ax
        let svc = PermissionsService(
          accessibilityReader: { [weak self] in
            let value = ax.read()
            Task { @MainActor in self?.tick() }
            return value
          },
          microphoneReader: {
            microphone ?? AVCaptureDevice.authorizationStatus(for: .audio)
          },
          openMicrophoneSettings: { [unowned self] _ in
            paneOpens += 1
            onPaneOpen?()
            tick()
          },
          accessibilityPrompter: { [unowned self] in
            prompts += 1
            onPrompt?()
            Task { @MainActor [weak self] in self?.promptTurnsEnded += 1 }
            let grants =
              promptAnswers.map { prompts <= $0.count && $0[prompts - 1] } ?? grantOnPrompt
            if grants { trusted = true }
            tick()
            return trusted
          },
          permissionPollIntervalNanoseconds: poll,
          initialSnapshot: PermissionsService.Snapshot(
            microphoneStatus: microphone ?? AVCaptureDevice.authorizationStatus(for: .audio),
            accessibilityGranted: trusted),
          selfHeal: PermissionsService.AccessibilitySelfHeal(
            bundleID: "com.enviouswispr.app.dev",
            reset: { @MainActor [unowned self] id in
              resets.append(id)
              await onReset?()
              if outcome == .skippedTrusted { trusted = true }
              return outcome
            },
            report: { [unowned self] in reports.append(($0, $1)) }),
          onboardingEverCompleted: { onboarded },
          flagStore: flags, now: { [unowned self] in clock })
        svc.onPermissionChange = { [weak self] in self?.tick() }
        return svc
      }

      func tick() { if let watched { waiters.notify(reached: watched()) } }

      /// True once `counter` reaches `target`; false with a recorded issue at the deadline.
      func wait(_ counter: @escaping () -> Int, reaches target: Int) async -> Bool {
        if counter() >= target { return true }
        watched = counter
        let id = UUID()
        let deadline = Task { @MainActor in
          try? await Task.sleep(for: .seconds(5))  // deadline-fallback: fail fast if the signal never arrives
          waiters.resume(id: id)
        }
        await withCheckedContinuation { waiters.install(id: id, target: target, $0) }
        deadline.cancel()
        watched = nil
        return counter() >= target
      }

      /// True once `condition` holds, re-checked on every read and every permission change.
      func wait(until condition: @escaping () -> Bool) async -> Bool {
        await wait({ condition() ? 1 : 0 }, reaches: 1)
      }

      deinit { UserDefaults().removePersistentDomain(forName: suite) }
    }

    @Test("returning user: Grant resets only our entry once, reports it, prompts, opens the pane")
    func returningUserIsRepaired() async {
      let h = Harness()
      let svc = h.service()
      #expect(svc.requestAccessibilityAccess() == false)
      _ = svc.requestAccessibilityAccess()  // a second press while the repair runs: plain prompt
      #expect(await h.wait({ h.paneOpens }, reaches: 1))
      #expect(h.resets == ["com.enviouswispr.app.dev"])
      #expect(h.prompts == 2)
      #expect(h.reports.map(\.status) == ["reset"])
      #expect(h.reports.first?.healID.count == 36)
    }

    @Test("granted before on this build (no Setup flag): the stored flag allows the repair")
    func everGrantedFlagSurvivesRelaunch() async {
      let h = Harness()
      h.trusted = true
      _ = h.service(onboarded: false)  // first launch reads granted and stores the flag
      h.trusted = false
      h.outcome = .failed
      let relaunched = h.service(onboarded: false)
      _ = relaunched.requestAccessibilityAccess()
      #expect(await h.wait({ h.paneOpens }, reaches: 1))
      #expect(h.reports.map(\.status) == ["reset_failed"])
    }

    @Test(
      "switch back on before the reset (queued or at launch): no outcome, granted shown at once",
      arguments: [false, true])
    func trustReturnedSkipsAndShowsGranted(atLaunch: Bool) async {
      let h = Harness()
      h.outcome = .skippedTrusted  // the launch-time check: the fake turns the switch on first
      let svc = h.service()
      _ = svc.requestAccessibilityAccess()
      #expect(svc.accessibilityGranted == false)
      if !atLaunch { h.trusted = true }  // turned on before the queued repair runs
      // A trust read, then the refresh read that ends the skip.
      #expect(await h.wait(until: { svc.accessibilityGranted }))
      #expect(h.reports.isEmpty)
      #expect(h.paneOpens == 0)
      #expect(h.resets.count == (atLaunch ? 1 : 0))
    }

    @Test("new user, trusted app, unlisted id and simulation never reset")
    func controlsNeverReset() {
      let newUser = Harness()
      let trusted = Harness()
      let simulated = Harness()
      trusted.trusted = true
      let services = [newUser.service(onboarded: false), trusted.service(), simulated.service()]
      services[2].simulated = .init(accessibility: false)
      for svc in services { _ = svc.requestAccessibilityAccess() }
      #expect([newUser, trusted, simulated].allSatisfy { $0.resets.isEmpty })
      let prompts: [Int] = [newUser.prompts, trusted.prompts, simulated.prompts]
      #expect(prompts == [1, 1, 0])
      for id in ["com.apple.dt.xctest.tool", nil] as [String?] {
        let heal = PermissionsService.AccessibilitySelfHeal(bundleID: id) { _ in Outcome.reset }
        #expect(heal == nil)
      }
    }

    @Test("a reset that runs out of time opens the pane with no prompt")
    func timedOutResetOpensPaneOnly() async {
      let h = Harness()
      h.outcome = .timedOut
      let svc = h.service()
      _ = svc.requestAccessibilityAccess()
      #expect(await h.wait({ h.paneOpens }, reaches: 1))
      #expect(h.prompts == 0)  // no further Accessibility call after a stalled reset
      #expect(h.reports.map(\.status) == ["reset_failed"])
    }

    @Test("a repair prompt that answers no clears a stale granted read and arms the retry")
    func falsePromptAnswerIsApplied() async {
      let h = Harness()
      h.promptAnswers = [false]
      let svc = h.service(poll: 2_000_000)
      // While the reset runs, a read publishes granted. The switch reads on until the prompt, so
      // a 2 ms poll cannot replace that value early. The prompt's no is the real state.
      var staleRead: PermissionQueryOutcome<Bool>?
      h.onReset = { [unowned h] in
        h.trusted = true
        staleRead = await svc.refreshAccessibilityStatusAsync()
      }
      var grantedAtPrompt: Bool?
      h.onPrompt = { [unowned h] in
        grantedAtPrompt = svc.accessibilityGranted
        h.trusted = false
      }
      var grantedAtPaneOpen: Bool?
      h.onPaneOpen = { grantedAtPaneOpen = svc.accessibilityGranted }
      _ = svc.requestAccessibilityAccess()
      #expect(await h.wait({ h.paneOpens }, reaches: 1))
      #expect(staleRead == .value(true))
      #expect(grantedAtPrompt == true)  // the stale granted read was in place when it asked
      #expect(grantedAtPaneOpen == false)  // the prompt's no replaced the stale granted read
      #expect(await h.wait({ h.prompts }, reaches: 2))  // the retry still comes
    }

    @Test(
      "a repair's retry prompt ends when Accessibility returns, so a later switch-off gets none")
    func retryEndsWhenTrustReturns() async {
      let h = Harness()
      h.promptAnswers = [false]
      let svc = h.service(poll: 300_000_000)  // the first poll comes well after the steps below
      _ = svc.requestAccessibilityAccess()
      #expect(await h.wait({ h.paneOpens }, reaches: 1))  // the repair armed its retry
      h.trusted = true  // turned on in System Settings; a background read sees it
      #expect(await svc.refreshAccessibilityStatusAsync() == .value(true))
      h.trusted = false  // switched off again before the next poll
      #expect(await svc.refreshAccessibilityStatusAsync() == .value(false))
      let reads = h.reads
      #expect(await h.wait({ h.reads }, reaches: reads + 2))  // two polls read the switch-off
      #expect(h.prompts == 1)  // the old repair's retry never ran against the new switch-off
    }

    @Test(
      "after a repair one more prompt comes on the next poll only while untrusted, never later",
      arguments: [false, true])
    func promptRetryOnlyWhileUntrusted(promptGrants: Bool) async {
      let h = Harness()
      // Every answer and the edge observer are in place before Grant: the 2 ms retry tick can run
      // at any time after the pane opens.
      h.promptAnswers = [promptGrants, !promptGrants]  // the retry prompt itself restores trust
      let svc = h.service(poll: 2_000_000)
      var grantedAtPaneOpen: Bool?
      h.onPaneOpen = { grantedAtPaneOpen = svc.accessibilityGranted }
      // True when the grant edge runs inside the turn of the prompt that granted (a later poll's
      // read would come after that turn ended).
      var edgeInPromptTurn: Bool?
      svc.onAccessibilityGranted = {
        edgeInPromptTurn = h.promptTurnsEnded < h.prompts
        h.tick()
      }
      _ = svc.requestAccessibilityAccess()
      #expect(await h.wait({ h.paneOpens }, reaches: 1))
      // The repair prompt's own answer is applied before the pane opens, both ways.
      #expect(grantedAtPaneOpen == promptGrants)
      if promptGrants {
        #expect(edgeInPromptTurn == true)
        h.trusted = false  // a later revoke after the granted repair
        svc.refreshAccessibilityStatus()
        svc.restartMonitoringIfNeeded()
        let reads = h.reads
        #expect(await h.wait({ h.reads }, reaches: reads + 4))  // several monitor ticks
        #expect(h.prompts == 1)
      } else {
        #expect(await h.wait({ h.prompts }, reaches: 2))
        #expect(await h.wait(until: { edgeInPromptTurn != nil }))
        #expect(edgeInPromptTurn == true)  // granted on the retry prompt's own turn, not a poll
        #expect(h.prompts == 2)
      }
    }
  }

#endif
