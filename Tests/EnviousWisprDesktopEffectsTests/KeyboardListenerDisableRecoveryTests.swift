#if DEBUG
  import Foundation
  import Testing
  import os

  @testable import EnviousWisprDesktopEffects

  /// #4532 §17.6: what a noticed tap disable does, with fake tap operations.
  ///
  /// Product Outcome: when this fails, a tap whose Accessibility entry was removed is re-enabled
  /// and keeps all key input on the Mac frozen, waits out the storm cooldown, or an ordinary OS
  /// disable tears down a working shortcut.
  @Suite(.tags(.productOutcome))
  struct KeyboardListenerDisableRecoveryTests {
    /// The fake OS: trust, whether a test tap can be made, and every tap operation, counted.
    final class FakeOS: @unchecked Sendable {
      private let lock = OSAllocatedUnfairLock()
      private var _canCreateTap = true
      var probes = 0, enables = 0, runLoopStops = 0
      /// Each notice the listener sent, by its kind's name (this target does not import Services).
      var told: [String] = []
      var canCreateTap: Bool {
        get { lock.withLock { _canCreateTap } }
        set { lock.withLock { _canCreateTap = newValue } }
      }

      func listener(trusted: Bool = true) -> LiveKeyboardListener {
        LiveKeyboardListener(
          sink: { [self] event in
            lock.withLock { told.append(String(describing: event.kind)) }
            return .pass
          },
          isTrusted: { trusted },
          canCreateTap: { [self] in
            lock.withLock { probes += 1 }
            return canCreateTap
          })
      }

      var ops: LiveKeyboardListener.TapOps {
        LiveKeyboardListener.TapOps(
          enable: { [self] in enables += 1 }, isEnabled: { true },
          stopRunLoop: { [self] in runLoopStops += 1 })
      }
    }

    @Test("re-enable unless trusted and no fresh tap can be made; untrusted makes no test tap")
    func disableVerdicts() {
      var probes = 0
      func verdict(trusted: Bool, creates: Bool) -> LiveKeyboardListener.DisableVerdict {
        LiveKeyboardListener.disableVerdict(
          isTrusted: { trusted },
          canCreateTap: {
            probes += 1
            return creates
          })
      }
      #expect(verdict(trusted: false, creates: false) == .reenable)
      #expect(probes == 0)
      #expect(verdict(trusted: true, creates: true) == .reenable)
      #expect(verdict(trusted: true, creates: false) == .accessRevoked)
      #expect(probes == 2)
    }

    @Test(
      "at the storm threshold a removed entry still stops as revoked, with zero re-enables",
      arguments: [true, false])
    func revokedBeatsStorm(revoked: Bool) {
      let os = FakeOS()
      let listener = os.listener()
      for episode in 1...LiveKeyboardListener.stormEpisodes {
        if episode == LiveKeyboardListener.stormEpisodes { os.canCreateTap = !revoked }
        listener.noticeDisable(schedule: { $0() }, ops: { os.ops })
      }
      let enablesBeforeLast = LiveKeyboardListener.stormEpisodes - 1
      #expect(os.enables == enablesBeforeLast)  // the last disable is never re-enabled
      #expect(
        os.told.filter { $0 != "tapDisabled" } == [revoked ? "accessRevoked" : "stormStopped"])
      #expect(os.told.filter { $0 == "tapDisabled" }.count == LiveKeyboardListener.stormEpisodes)
      #expect(os.runLoopStops == 1)
      #expect(listener.terminalReason == (revoked ? .accessRevoked : .disableStorm))
      listener.noticeDisable(schedule: { $0() }, ops: { os.ops })  // after the stop: nothing
      #expect(os.enables == enablesBeforeLast)
    }

    @Test("the callback and the watchdog noticing one disable share one recovery")
    func bothEntryPathsShareOneRecovery() {
      let os = FakeOS()
      let listener = os.listener()
      var queued: [() -> Void] = []
      listener.noticeDisable(schedule: { queued.append($0) }, ops: { os.ops })  // callback
      listener.noticeDisable(schedule: { queued.append($0) }, ops: { os.ops })  // watchdog
      #expect(queued.count == 1)
      // #5331: one disable notice per episode, sent before recovery runs.
      #expect(os.told == ["tapDisabled"])
      queued.forEach { $0() }
      #expect(os.enables == 1)
      #expect(os.probes == 1)
      let health = listener.health()
      #expect(health.disableEpisodes == 1)
      #expect(health.reenables == 1)
      #expect(health.terminal == nil)
    }
  }
#endif
