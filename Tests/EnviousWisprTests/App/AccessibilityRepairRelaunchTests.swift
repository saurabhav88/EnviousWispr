import EnviousWisprServices
import Foundation
import Testing

#if DEBUG

  /// #4532 W2''/W3'': the one repair restart for a stuck shortcut.
  ///
  /// Product Outcome: when this fails, Grant on a stuck shortcut does nothing or restarts in a
  /// loop, a restart is lost or acted on twice, or the app reports a repair it never verified.
  @Suite("Accessibility repair restart (#4532)", .tags(.productOutcome), .serialized)
  @MainActor
  struct AccessibilityRepairRelaunchTests {
    typealias Harness = AccessibilitySmartGrantTests.Harness
    let key = PermissionsService.healAfterRelaunchKey

    /// Records each restart request with its commit (AppKit quits) and refusal actions.
    @MainActor
    final class Relauncher {
      var commits: [() -> Void] = [], refusals: [(Bool) -> Void] = [], stillWanted: [() -> Bool] = []
      var kinds: [PermissionsService.RepairRelaunchKind] = []
      init(_ svc: PermissionsService) {
        svc.requestRepairRelaunch = { [unowned self] kind, commit, refused, wanted in
          kinds.append(kind)
          commits.append(commit)
          refusals.append(refused)
          stillWanted.append(wanted)
        }
      }
    }

    /// A fresh launch: the marker (if any) is stored, an earlier listener result may arrive, then
    /// the launch refresh reads the marker.
    func launch(_ h: Harness, marker: Any?, trusted: Bool, early: Bool? = nil) async
      -> PermissionsService
    {
      h.trusted = trusted
      h.flags.set(marker, forKey: key)
      let svc = h.service()
      if early == true { svc.noteListenerInstalled() }
      svc.refreshOnLaunch()
      await svc.awaitRepairMarkerDecision()  // the marker's background read decides
      return svc
    }

    @Test("Grant while stuck asks for one restart; a refusal reports once; the commit writes the marker")
    func grantRequestsOneRestart() async {
      let h = Harness()
      h.trusted = true
      let svc = h.service()
      let relauncher = Relauncher(svc)
      svc.setAccessibilityStuck(true)
      #expect(svc.accessibilityProblem == .stuckWillRestart)
      #expect(svc.requestAccessibilityAccess() == false)
      _ = svc.requestAccessibilityAccess()  // a repeat click shares the first request
      #expect(relauncher.commits.count == 1)
      #expect(h.resets.isEmpty && h.prompts == 0 && h.paneOpens == 0)
      relauncher.refusals[0](false)  // helper failed or quit refused
      // Nothing restarted: the pane opens as the other way out, and the restart can be retried.
      #expect(h.paneOpens == 1)
      #expect(svc.accessibilityProblem == .stuckWillRestart)
      _ = svc.requestAccessibilityAccess()
      #expect(relauncher.commits.count == 2)
      #expect(h.flags.object(forKey: key) == nil)  // nothing written before AppKit commits
      let mainReads = h.ax.mainThreadReads
      #expect(relauncher.stillWanted[1]())
      // Checked every second while the restart waits: the cached read, never a live one.
      #expect(h.ax.mainThreadReads == mainReads)
      relauncher.commits[1]()  // AppKit commits while the request is still wanted
      let marker = h.flags.dictionary(forKey: key)
      let restarts = h.reports.map(\.status).filter { $0.hasPrefix("relaunch") }
      #expect(restarts == ["relaunch_refused", "relaunch"])
      #expect(Set(h.reports.map(\.healID)).count == 1)
      #expect(marker?["id"] as? String == h.reports.last?.healID)
      #expect(marker?["t"] as? Double == h.clock.timeIntervalSince1970)
      h.flags.removeObject(forKey: key)
      h.trusted = false  // switched off while the restart waits
      _ = relauncher.stillWanted[1]()  // starts a background read
      #expect(await h.wait(until: { !relauncher.stillWanted[1]() }))  // the next check sees it
      h.trusted = true
      #expect(await svc.refreshAccessibilityStatusAsync() == .value(true))
      #expect(!relauncher.stillWanted[1]())  // #4923: a request no longer wanted stays so
      relauncher.commits[1]()
      #expect(h.flags.object(forKey: key) == nil)  // and commits nothing
      // The shortcut recovers while the restart waits: the request is no longer wanted.
      svc.noteListenerInstalled()
      svc.setAccessibilityStuck(false)
      #expect(!relauncher.stillWanted[1]())
    }

    @Test("Accessibility switched off while stuck: Grant takes the ordinary repair, never a restart")
    func revokedWhileStuckTakesOrdinaryRepair() async {
      let h = Harness()
      h.trusted = true
      let svc = h.service()
      let relauncher = Relauncher(svc)
      svc.setAccessibilityStuck(true)
      _ = svc.requestAccessibilityAccess()
      #expect(relauncher.commits.count == 1 && relauncher.stillWanted[0]())
      h.trusted = false  // switched off before the quit
      await svc.refreshAccessibilityStatusAsync()  // every surface now says not allowed
      #expect(!relauncher.stillWanted[0]())  // the queued restart is no longer wanted
      #expect(svc.accessibilityProblem == .notAllowed)
      relauncher.refusals[0](true)  // no longer wanted: cancelled
      #expect(h.reports.last?.status == "relaunch_cancelled")
      _ = svc.requestAccessibilityAccess()  // read live at the click: Smart Grant, not a restart
      #expect(await h.wait({ h.paneOpens }, reaches: 1))  // the Smart Grant repair ran
      #expect(relauncher.commits.count == 1)
      #expect(h.resets == ["com.enviouswispr.app.dev"])
    }

    @Test("a malformed, future or expired marker is deleted and never acted on")
    func badMarkersAreIgnored() async {
      let h = Harness()
      let now = h.clock.timeIntervalSince1970
      let id = UUID().uuidString
      let bad: [Any] = [
        "x", ["t": now, "id": "not-a-uuid"], ["t": "now", "id": id], ["t": now + 5, "id": id],
        ["t": now - 121, "id": id],
      ]
      for marker in bad {
        let svc = await launch(h, marker: marker, trusted: true)
        #expect(h.flags.object(forKey: key) == nil)
        svc.setAccessibilityStuck(true)
      }
      #expect(h.reports.allSatisfy { $0.status == "stuck" })
      #expect(h.resets.isEmpty)
    }

    @Test("trusted after the restart: the first real listener result settles the outcome once")
    func trustedOutcome() async {
      let h = Harness()
      let id = UUID().uuidString
      let valid: [String: Any] = ["t": h.clock.timeIntervalSince1970 - 30, "id": id]
      let first = await launch(h, marker: valid, trusted: true, early: true)  // an install before the read
      #expect(h.flags.object(forKey: key) == nil)  // read once, deleted before acting
      let firstRelauncher = Relauncher(first)
      first.setAccessibilityStuck(true)  // a later, separate failure may restart again
      _ = first.requestAccessibilityAccess()
      #expect(firstRelauncher.commits.count == 1)
      _ = await launch(h, marker: valid, trusted: true)  // hotkeys off: no result, no outcome
      let svc = await launch(h, marker: valid, trusted: true)
      let relauncher = Relauncher(svc)
      svc.setAccessibilityStuck(true)  // two trusted tap failures: the restart did not fix it
      _ = svc.requestAccessibilityAccess()  // the restart is spent: the pane only
      #expect(relauncher.commits.isEmpty)
      #expect(h.paneOpens == 1)
      svc.noteListenerInstalled()  // a real install ends the episode and re-arms the restart
      svc.setAccessibilityStuck(false)
      svc.setAccessibilityStuck(true)  // a later, separate failure
      _ = svc.requestAccessibilityAccess()
      #expect(relauncher.commits.count == 1)
      let statuses = h.reports.map(\.status)
      #expect(statuses == ["relaunch_fixed", "stuck", "stuck", "relaunch_still_stuck", "stuck"])
      let sameAsRestart = h.reports.map { $0.healID == id }
      #expect(sameAsRestart == [true, false, true, true, false])
    }

    @Test("a restart fixed by a later install is fixed, never first reported still stuck")
    func oneFailureIsNotTheOutcome() async {
      let h = Harness()
      let id = UUID().uuidString
      let svc = await launch(h, marker: ["t": h.clock.timeIntervalSince1970, "id": id], trusted: true)
      svc.noteListenerInstalled()  // after one failed install, the retry worked
      svc.setAccessibilityStuck(true)  // a later failure is a new episode, not this outcome
      #expect(h.reports.map(\.status) == ["relaunch_fixed", "stuck"])
      #expect(h.reports.last?.healID != id)
    }

    @Test("a separate repair after the restart settles it still stuck; its install is not credited")
    func laterRepairIsNotCreditedToTheRestart() async {
      let h = Harness()
      let id = UUID().uuidString
      let svc = await launch(h, marker: ["t": h.clock.timeIntervalSince1970, "id": id], trusted: true)
      h.trusted = false  // switched off before any install settled the restart
      await svc.refreshAccessibilityStatusAsync()
      _ = svc.requestAccessibilityAccess()  // Grant: the Smart Grant repair
      #expect(await h.wait({ h.paneOpens }, reaches: 1))
      svc.noteListenerInstalled()  // the install after the new repair
      #expect(h.reports.map(\.status) == ["relaunch_still_stuck", "reset"])
      #expect(h.reports.first?.healID == id)
    }

    @Test("access switched off and on by hand after the restart: the restart is not credited")
    func manualRegrantIsNotCreditedToTheRestart() async {
      let h = Harness()
      let id = UUID().uuidString
      let svc = await launch(h, marker: ["t": h.clock.timeIntervalSince1970, "id": id], trusted: true)
      h.trusted = false
      await svc.refreshAccessibilityStatusAsync()  // the switch-off is observed before any install
      h.trusted = true
      await svc.refreshAccessibilityStatusAsync()
      svc.noteListenerInstalled()  // the install after the manual grant
      #expect(h.reports.map(\.status) == ["relaunch_still_stuck"])
      #expect(h.reports.first?.healID == id)
    }

    @Test(
      "listener results around the launch read keep the restart's id and settle it once",
      arguments: [false, true])
    func listenerResultsDuringLaunchRead(readIsHeld: Bool) async throws {
      let h = Harness()
      let id = UUID().uuidString
      h.trusted = true
      h.flags.set(["t": h.clock.timeIntervalSince1970, "id": id], forKey: key)
      let svc = h.service()
      let entered = BoundedWait.Signal()
      h.ax.hold(entered: entered)  // the marker's background read stays pending
      svc.refreshOnLaunch()
      // true: the reports come while the read is held; false: before the read starts.
      if readIsHeld { try await BoundedWait.until(entered) }
      svc.setAccessibilityStuck(true)  // the first listener result: still stuck
      svc.noteListenerInstalled()  // a later recovery is not this restart's outcome
      svc.setAccessibilityStuck(false)
      svc.setAccessibilityStuck(true)  // a new episode while the read is pending: its own id
      h.ax.release()
      await svc.awaitRepairMarkerDecision()
      #expect(h.reports.map(\.status) == ["stuck", "stuck", "relaunch_still_stuck"])
      #expect(h.reports.map { $0.healID == id } == [true, false, true])
    }

    @Test("an install before the launch read keeps the restart available after a timed-out read")
    func earlyInstallKeepsRestartWhenReadTimesOut() async {
      let h = Harness()
      h.trusted = true
      h.flags.set(["t": h.clock.timeIntervalSince1970, "id": UUID().uuidString], forKey: key)
      let svc = h.service()
      let relauncher = Relauncher(svc)
      svc.noteListenerInstalled()
      h.ax.hold()  // the read does not finish within its 2 s
      svc.refreshOnLaunch()
      await svc.awaitRepairMarkerDecision()  // decided while the read is still held
      #expect(!h.reports.contains { $0.status.hasPrefix("relaunch") })  // a timeout settles nothing
      h.ax.release()
      svc.setAccessibilityStuck(true)
      _ = svc.requestAccessibilityAccess()
      #expect(relauncher.commits.count == 1)  // the restart, not the pane only
    }

    @Test("a restart request left by an ended episode never blocks the next episode's Fix Now")
    func newEpisodeGetsItsOwnRestartRequest() throws {
      let h = Harness()
      h.trusted = true
      let svc = h.service()
      let relauncher = Relauncher(svc)
      svc.setAccessibilityStuck(true)
      _ = svc.requestAccessibilityAccess()  // waits for busy work to finish
      svc.setAccessibilityStuck(false)  // e.g. the shortcut moved to a key that needs no listener
      svc.setAccessibilityStuck(true)  // moved back: a new episode
      _ = svc.requestAccessibilityAccess()
      // #4923: one restart at a time. The new episode's request waits for the old one, which is
      // no longer wanted and cancels itself at its next check (about a second in the app).
      #expect(relauncher.commits.count == 1 && !relauncher.stillWanted[0]())
      relauncher.refusals[0](true)  // the old request cancels itself
      try #require(relauncher.commits.count == 2)  // the new episode's own restart takes over
      #expect(relauncher.stillWanted[1]())
      _ = svc.requestAccessibilityAccess()  // a repeat click joins the new request
      #expect(relauncher.commits.count == 2)
    }

    @Test("the launch after a repair restart never reads Accessibility on the main thread")
    func markerLaunchReadsOffMain() async {
      for trusted in [true, false] {
        let h = Harness()
        _ = await launch(
          h, marker: ["t": h.clock.timeIntervalSince1970, "id": UUID().uuidString], trusted: trusted)
        if !trusted { #expect(await h.wait({ h.paneOpens }, reaches: 1)) }  // the Smart Grant ran
        #expect(h.reads >= 1)  // the decision came from a real read
        #expect(h.ax.mainThreadReads == 0)
      }
    }

    @Test("not trusted after the restart: Smart Grant repairs under the same id")
    func untrustedRunsSmartGrant() async {
      let h = Harness()
      let id = UUID().uuidString
      let svc = await launch(h, marker: ["t": h.clock.timeIntervalSince1970, "id": id], trusted: false)
      #expect(await h.wait({ h.paneOpens }, reaches: 1))
      #expect(svc.accessibilityGranted == false)
      #expect(h.resets.count == 1)
      #expect(h.reports.map(\.status) == ["reset"])
      #expect(h.reports.first?.healID == id)
    }
  }

#endif
