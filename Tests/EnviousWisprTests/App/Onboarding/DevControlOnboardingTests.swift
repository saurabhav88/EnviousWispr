#if DEBUG
  import AppKit
  import EnviousWisprCore
  import Foundation
  import Testing

  @testable import EnviousWisprAppKit
  @testable import EnviousWisprServices

  /// #4528 C2c.2a: the new Setup's DEBUG door session and Setup's single owner.
  ///
  /// **Harness Contract.** When this fails, CLI UAT drives the wrong workflow, runs the new
  /// coordinator while the old onboarding still writes Setup's settings, reports a refused step
  /// as moved, or a status read changes Setup.
  @MainActor
  @Suite(.tags(.harnessContract))
  struct DevControlOnboardingTests {
    // The window test reaches AppKit window code; NSApp is nil in a non-hosted run until this.
    init() { _ = NSApplication.shared }

    private final class Box {
      var built = 0
      /// The owner's read-only answer the catalog query records (nil: the query does nothing).
      var ownerAnswer: OnboardingDownloadPhase?
      var queries = 0
      var queried: (() -> Void)?
    }

    private static func make(
      _ world: OnboardingCoordinatorTests.World = .init(),
      box: Box = Box(),
      telemetry: OnboardingTelemetryObserver? = nil,
      snapshot: @escaping () -> OnboardingDownloadSnapshot? = { nil },
      uptime: @escaping () -> TimeInterval = { 0 }
    ) -> (DevControlOnboarding, OnboardingCoordinatorTests.World) {
      let door = DevControlOnboarding(
        setupSession: SetupSession { _ in
          box.built += 1
          let coordinator = world.coordinator()
          let runtime = OnboardingRuntime(
            coordinator: coordinator, facts: OnboardingLiveFacts(),
            inputs: .init(
              readObservedFacts: { AnyHashable(0) }, downloadSnapshot: snapshot,
              downloadsFinished: { false }, sampleAppleIntelligence: { .available },
              recheckAppleIntelligence: {}, now: { Date(timeIntervalSince1970: 0) },
              uptime: uptime,
              // deadline-fallback: timers wait until stop() cancels them.
              sleep: { _ in try? await Task.sleep(for: .seconds(3600)) },
              pollInterval: .seconds(3600)))
          return .init(
            coordinator: coordinator, runtime: runtime, telemetry: telemetry,
            downloadPhases: { choices in
              (choices.speech.map { world.speechPhase[$0] ?? .notStarted }, nil)
            },
            resolveInstalled: {
              box.queries += 1
              if let answer = box.ownerAnswer { world.speechPhase[.parakeet] = answer }
              box.queried?()
            })
        },
        checkpointData: { world.checkpoint }, legacyState: { world.legacy })
      return (door, world)
    }

    @Test("status reads the flow's recommendation and download phases")
    func launchHoldAndStatusFields() async {
      let (door, world) = Self.make()
      world.speechPhase[.parakeet] = .installed
      _ = door.begin()
      _ = await door.send(["event": "next"])
      _ = await door.send(["event": "next"])
      _ = await door.send(["event": "chooseSpeech", "value": "parakeet"])
      let status = Self.payload(door.status())
      let recommended = status?["recommended"] as? [String: Any]
      #expect(recommended?["speech"] as? String == "parakeet")
      #expect(recommended?["polish"] as? String == "eg1.mini")
      #expect(recommended?["rulesVersion"] as? String == "rules-a")  // the World's captured version
      #expect((status?["downloads"] as? [String: Any])?["speech"] as? String == "installed")
      // The catalog reads every engine's phase without choosing one: the pick stays Parakeet.
      let catalog = status?["catalog"] as? [String: Any]
      let speechCatalog = catalog?["speech"] as? [String: Any]
      #expect(speechCatalog?["parakeet"] as? String == "installed")
      #expect(speechCatalog?["whisper"] as? String == "notStarted")
      let polishIDs = Set(((catalog?["polish"] as? [String: Any]) ?? [:]).keys)
      #expect(polishIDs.contains("eg1.mini"))
      let after = Self.payload(door.status())
      #expect((after?["choices"] as? [String: Any])?["speech"] as? String == "parakeet")
      _ = door.stop()
    }

    @Test(
      "a cold Parakeet admission with no pick is answered by one read-only owner query, never a choice"
    )
    func catalogResolvesColdAdmission() async {
      let box = Box()
      box.ownerAnswer = .installed  // upgrade-served Parakeet the base mirror does not show
      let (door, world) = Self.make(box: box)
      world.speechPhase[.parakeet] = .unknown  // empty admission cache
      let queried = AsyncStream<Void> { continuation in
        box.queried = { continuation.yield() }
      }
      _ = door.reset()  // its own status reply may already start the query
      let first = Self.payload(door.status())
      let firstSpeech = (first?["catalog"] as? [String: Any])?["speech"] as? [String: Any]
      #expect(firstSpeech?["parakeet"] as? String == "unknown")
      var signals = queried.makeAsyncIterator()
      _ = await signals.next()  // the owner query ran (its own signal, no timer)
      _ = Self.payload(door.status())  // a second read while answered starts nothing new
      let second = Self.payload(door.status())
      let speech = (second?["catalog"] as? [String: Any])?["speech"] as? [String: Any]
      #expect(speech?["parakeet"] as? String == "installed")
      #expect(box.queries == 1, "repeated status reads started \(box.queries) owner queries")
      let picks = second?["choices"] as? [String: Any]
      #expect(picks?["speech"] is NSNull, "the query chose an engine")
      _ = door.stop()
    }

    private static func payload(_ result: DevControlDispatcher.Result) -> [String: Any]? {
      if case .ok(let payload, _) = result { return payload }
      return nil
    }

    private static func code(_ result: DevControlDispatcher.Result) -> String? {
      if case .error(let code, _) = result { return code }
      return nil
    }

    /// #5456 Live UAT probe: one bounded stall, refused without a positive number.
    @Test("stall-main replies first, caps the stall at 3 s and refuses a bad length")
    func stallMainIsBounded() {
      let (door, _) = Self.make()
      #expect(Self.code(door.stallMain(["seconds": -1])) != nil, "a negative stall was accepted")
      #expect(Self.code(door.stallMain(["seconds": Double.nan])) != nil, "NaN was accepted")
      // Replies before the stall runs (a later main-queue turn), with the capped length.
      #expect(Self.payload(door.stallMain(["seconds": 60]))?["stallSeconds"] as? Double == 3)
    }

    @Test("status only reads: it builds no session and changes nothing")
    func statusReadsOnly() {
      let box = Box()
      let (door, world) = Self.make(box: box)
      let reply = Self.payload(door.status())
      #expect(reply?["sessionBuilt"] as? Bool == false)
      #expect(box.built == 0 && world.log.isEmpty)
    }

    @Test(
      "present needs the running backend session, refocuses one window, and stop closes it (D0)")
    func presentLifecycle() async {
      let (door, _) = Self.make()
      #expect(Self.code(door.present()) == "rejected", "presented with no session")
      _ = door.begin()
      let first = Self.payload(door.present())
      #expect(first?["presented"] as? Bool == true && first?["step"] as? String == "welcome")
      _ = await door.send(["event": "next"])
      let again = Self.payload(door.present())  // refocus: same flow, not restarted
      #expect(again?["presented"] as? Bool == true && again?["step"] as? String == "language")
      #expect(NSApp.windows.filter { $0.title == "Setup" && $0.isVisible }.count == 1)
      _ = door.stop()
      #expect(Self.payload(door.status())?["presented"] as? Bool == false)
      #expect(NSApp.windows.filter { $0.title == "Setup" && $0.isVisible }.isEmpty)
    }

    @Test("Skip ahead and Keep waiting go through the runtime's checks; refusals say why (#4845)")
    func skipAheadPresses() async throws {
      // When this fails, a DEBUG run can open Practice where the screen would refuse, or a
      // refusal is reported as something it is not.
      let world = OnboardingCoordinatorTests.World()
      world.speechPhase[.parakeet] = .installed
      world.polishPhase[.egOne(.mini)] = .downloading(fraction: 0.3)
      var saved = OnboardingFlowState()
      saved.step = .gettingReady
      saved.choices = OnboardingChoices(languageMode: .auto, speech: .parakeet, polish: "eg1.mini")
      world.checkpoint = try OnboardingCheckpoint(
        state: saved, startedAt: Date(timeIntervalSince1970: 1),
        savedAt: Date(timeIntervalSince1970: 2)
      ).encoded()
      let speech = OnboardingDownloadSnapshot.Pick(
        id: "speech:parakeet", phase: .installed, downloadedBytes: nil, totalBytes: nil)
      let polish = OnboardingDownloadSnapshot.Pick(
        id: "polish:eg1.mini", phase: .downloading(fraction: nil), downloadedBytes: nil,
        totalBytes: nil)
      let (door, _) = Self.make(
        world, snapshot: { .init(speech: speech, polish: polish) }, uptime: { world.uptime })
      defer { _ = door.stop() }
      _ = door.begin()
      _ = door.present()  // the window opens on Getting ready: a new offer visit at 0
      func send(_ args: [String: Any]) async -> [String: Any]? { Self.payload(await door.send(args)) }

      var reply = await send(["event": "skipAhead"])
      #expect(reply?["outcome"] as? String == "refused")
      #expect(reply?["reason"] as? String == "no Skip ahead offer is showing")
      world.uptime = 61  // a minute on Getting ready: the card shows
      reply = await send(["event": "skipAhead", "pick": "eg1.full"])
      #expect(reply?["reason"] as? String == "the offer is for eg1.mini, not eg1.full")
      reply = await send(["event": "keepWaiting", "visit": 999])
      #expect(reply?["reason"] as? String == "the offer belongs to another window visit")
      #expect(reply?["step"] as? String == "gettingReady")
      // A malformed field is refused outright, never read as "the offer showing now".
      #expect(Self.code(await door.send(["event": "skipAhead", "visit": "999"])) == "badArgs")
      #expect(Self.code(await door.send(["event": "skipAhead", "pick": 7])) == "badArgs")
      #expect(Self.payload(door.status())?["step"] as? String == "gettingReady")

      reply = await send(["event": "keepWaiting"])
      #expect(reply?["outcome"] as? String == "stayed")
      let offer = reply?["skipAhead"] as? [String: Any]
      #expect(offer?["form"] as? String == "line" && offer?["pick"] as? String == "eg1.mini")
      reply = await send(["event": "skipAhead"])
      #expect(reply?["outcome"] as? String == "moved" && reply?["step"] as? String == "practice")
      #expect((reply?["skipAhead"] as? [String: Any])?["deferredPolish"] as? String == "eg1.mini")

      // The reducer's event itself is never sendable.
      #expect(Self.code(await door.send(["event": "skipAheadAccepted"])) == "badArgs")
    }

    @Test("closing the Setup window keeps the flow; placeholders send no screen rows (D0, M67)")
    func closeKeepsFlowAndPlaceholdersSendNothing() async throws {
      let recorder = OnboardingTelemetryObserverTests.Recorder()
      let observer = recorder.observer()
      let (door, _) = Self.make(telemetry: observer)
      _ = door.begin()
      _ = await door.send(["event": "next"])
      _ = await door.send(["event": "chooseLanguage", "value": "auto"])
      _ = await door.send(["event": "next"])  // Speech pick: still a placeholder
      _ = door.present()
      _ = await door.send(["event": "compareSpeech"])  // another placeholder
      let window = try #require(NSApp.windows.first { $0.title == "Setup" && $0.isVisible })
      window.close()
      let status = Self.payload(door.status())
      #expect(status?["presented"] as? Bool == false)
      #expect(status?["active"] as? Bool == true && status?["step"] as? String == "speechCompare")
      #expect(recorder.rows.isEmpty, "a placeholder or step change sent screen rows")
      _ = door.present()  // reattaches to the same flow
      #expect(Self.payload(door.status())?["step"] as? String == "speechCompare")
      _ = door.stop()
    }

    @Test("steps moved with no window shown send no screen rows (D1, M67)")
    func hiddenStepsReportNothing() async {
      let recorder = OnboardingTelemetryObserverTests.Recorder()
      let observer = recorder.observer()
      let (door, _) = Self.make(telemetry: observer)
      _ = door.begin()
      _ = await door.send(["event": "next"])  // Language, no window
      _ = await door.send(["event": "back"])  // Welcome, still no window
      #expect(recorder.rows.isEmpty, "a hidden step sent a screen row")
      _ = door.stop()
    }

    @Test(
      "hide, navigate and mount while off screen, then show: one row, for the shown screen (D1, M67)"
    )
    func offScreenMountsReportOnlyWhenShown() throws {
      let recorder = OnboardingTelemetryObserverTests.Recorder()
      let observer = recorder.observer()
      let world = OnboardingCoordinatorTests.World()
      let coordinator = world.coordinator()
      coordinator.begin()
      let presenter = SetupWindowPresenter()
      presenter.isOnScreen = { $0.isVisible }  // no window-server occlusion in a test process
      presenter.show(coordinator: coordinator, telemetry: observer)
      let model = try #require(presenter.screenModel)
      model.screenMounted(.welcome, epoch: model.routeEpoch)
      #expect(recorder.rows.map(\.0) == ["welcome"])
      let window = try #require(NSApp.windows.first { $0.title == "Setup" && $0.isVisible })
      let note = Notification(name: NSWindow.didChangeOcclusionStateNotification, object: window)
      window.orderOut(nil)  // hidden without closing
      presenter.windowDidChangeOcclusionState(note)
      coordinator.send(.next)
      model.screenMounted(.language, epoch: model.routeEpoch)
      #expect(recorder.rows.map(\.0) == ["welcome"], "a screen mounted off screen sent a row")
      presenter.show(coordinator: coordinator, telemetry: observer)  // refocus: back on screen
      #expect(recorder.rows.map(\.0) == ["welcome", "language"])
      presenter.show(coordinator: coordinator, telemetry: observer)  // refocus again: nothing new
      presenter.windowDidChangeOcclusionState(note)
      #expect(recorder.rows.map(\.0) == ["welcome", "language"])
      presenter.dismiss()
      #expect(presenter.screenModel == nil && coordinator.onChange == nil)
    }

    @Test("the Setup window opens at its full size, centered left to right on its screen")
    func windowOpensCentered() throws {
      let world = OnboardingCoordinatorTests.World()
      let coordinator = world.coordinator()
      coordinator.begin()
      let presenter = SetupWindowPresenter()
      presenter.isOnScreen = { $0.isVisible }
      // #5444: a host whose own screen is short would cap the window; this checks the normal size.
      presenter.visibleFrame = { window in
        let area = (window.screen ?? NSScreen.main)?.visibleFrame ?? .zero
        return NSRect(
          x: area.minX, y: area.minY - 2000, width: area.width, height: area.height + 4000)
      }
      presenter.show(coordinator: coordinator, telemetry: nil)
      defer { presenter.dismiss() }
      let window = try #require(NSApp.windows.first { $0.title == "Setup" && $0.isVisible })
      let screen = try #require(window.screen ?? NSScreen.main)
      // #5452: the content runs up under the titlebar (Sunlit), so the size is checked as the
      // whole window: the frame AppKit gives a plain titled window around the Setup content.
      let plainFrame = NSWindow.frameRect(
        forContentRect: NSRect(
          x: 0, y: 0, width: SetupLayout.windowWidth, height: SetupLayout.contentHeight),
        styleMask: [.titled, .closable])
      #expect(window.frame.size == plainFrame.size)
      // A window centered before it had its size sits with its left edge at the middle.
      #expect(
        abs(window.frame.midX - screen.visibleFrame.midX) <= 1,
        "window midX \(window.frame.midX), screen midX \(screen.visibleFrame.midX)")
    }

    @Test("a completed install opens no session and keeps Setup unowned")
    func completedOpensNothing() {
      let world = OnboardingCoordinatorTests.World()
      world.legacy = .completed
      let (door, _) = Self.make(world)
      #expect(Self.payload(door.begin())?["opened"] as? Bool == false)
    }

    @Test("send reports moved, stayed and refused honestly; readiness cannot be sent")
    func sendOutcomes() async {
      let (door, _) = Self.make()
      #expect(Self.code(await door.send(["event": "next"])) == "rejected")  // No session yet.
      _ = door.begin()
      #expect(Self.payload(await door.send(["event": "next"]))?["outcome"] as? String == "moved")
      #expect(
        Self.payload(await door.send(["event": "chooseLanguage", "value": "de"]))?["outcome"] as? String
          == "stayed")
      _ = door.goto(["step": "permissions"])
      let refused = Self.payload(await door.send(["event": "next"]))
      #expect(refused?["outcome"] as? String == "refused")
      #expect(refused?["reason"] as? String == "microphone and accessibility are not both granted")
      #expect(Self.code(await door.send(["event": "readinessChanged"])) == "badArgs")
      #expect(Self.code(await door.send(["event": "chooseSpeech", "value": "dragon"])) == "badArgs")
    }

    @Test("goto positions and saves the step but proves nothing; done is refused")
    func gotoPositions() {
      let (door, world) = Self.make()
      _ = door.begin()
      let reply = Self.payload(door.goto(["step": "key"]))
      #expect(reply?["step"] as? String == "key")
      #expect(OnboardingCheckpoint.decode(world.checkpoint)?.step == .key)
      #expect((reply?["readiness"] as? [String: Any])?["microphone"] as? Bool == false)
      #expect(Self.code(door.goto(["step": "done"])) == "badArgs")
    }

    @Test("reset starts at Welcome through the runtime and the session is built once")
    func resetBuildsOnce() async {
      let box = Box()
      let (door, world) = Self.make(box: box)
      _ = door.begin()
      _ = await door.send(["event": "next"])
      let reply = Self.payload(door.reset())
      #expect(reply?["step"] as? String == "welcome" && world.log.contains("restart"))
      _ = door.reset()
      #expect(box.built == 1)
    }

    @Test("the door refuses choices no Setup button offers")
    func refusesUnofferedValues() {
      for args: [String: Any] in [
        ["event": "chooseLanguage", "value": "zz"],
        ["event": "choosePolish", "value": "eg1.huge"],
        ["event": "choosePolish", "value": OnboardingChoices.polishOff],
        ["event": "chooseCloud", "provider": "none", "model": "x"],
        ["event": "chooseCloud", "provider": "ollama", "model": "llama3"],
      ] {
        guard case .failure = DevControlOnboarding.event(from: args) else {
          Issue.record("accepted \(args)")
          continue
        }
      }
      guard
        case .success(.chooseLanguage(.locked("de"))) = DevControlOnboarding.event(
          from: ["event": "chooseLanguage", "value": "de"])
      else {
        Issue.record("de refused")
        return
      }
    }

    @Test("Restart Onboarding resets the same session and presents Welcome")
    func restartRouting() async {
      let world = OnboardingCoordinatorTests.World()
      let (door, _) = Self.make(world)
      let windows = AppWindowCoordinator(
        application: RecordingDesktopPresentationEffects(), showInDock: { true },
        isOnboardingComplete: { false })
      windows.mainWindowPresenter.frameName = ""
      windows.setupSession = door.setupSession
      defer { _ = door.stop() }
      _ = door.begin()
      _ = await door.send(["event": "next"])
      windows.restartOnboarding()
      #expect(door.session?.coordinator.state.step == .welcome)
      #expect(door.setupSession.presenter.isVisible)
      #expect(world.log.contains("restart"))
    }

    @Test("a launch with Setup unfinished shows Setup and leaves the main window unshown (#4842)")
    func launchShowsSetupFirst() {
      let world = OnboardingCoordinatorTests.World()
      let (door, _) = Self.make(world)
      let windows = AppWindowCoordinator(
        application: RecordingDesktopPresentationEffects(), showInDock: { false },
        isOnboardingComplete: { false })
      windows.mainWindowPresenter.frameName = ""
      windows.setupSession = door.setupSession
      defer {
        _ = door.stop()
        windows.mainWindowPresenter.window?.orderOut(nil)
      }
      windows.openFirstSurfaceAtLaunch(automaticallyOpenSetup: true)
      #expect(door.setupSession.presenter.isVisible)
      #expect(windows.mainWindowPresenter.window == nil)
    }

    @Test("Restart Setup from an open main window takes the main window off screen at once (#4842)")
    func restartHidesMainAtOnce() throws {
      let world = OnboardingCoordinatorTests.World()
      let (door, _) = Self.make(world)
      let windows = AppWindowCoordinator(
        application: RecordingDesktopPresentationEffects(), showInDock: { false },
        isOnboardingComplete: { false })
      windows.mainWindowPresenter.frameName = ""
      windows.setupSession = door.setupSession
      defer {
        _ = door.stop()
        windows.mainWindowPresenter.window?.orderOut(nil)
      }
      windows.showWindow()
      let main = try #require(windows.mainWindowPresenter.window)
      #expect(main.isVisible)
      windows.restartOnboarding()
      #expect(door.setupSession.presenter.isVisible)
      #expect(main.isVisible == false)
      // Ordered out, not closed: the same window comes back when Setup finishes.
      #expect(windows.mainWindowPresenter.window === main)
    }

    @Test(
      "a session visit begins once, abandons at most once, and a completed visit never abandons")
    func visitTerminals() {
      let progress = OnboardingProgress()
      let world = OnboardingCoordinatorTests.World()
      let setupSession = SetupSession(progress: progress) { _ in
        let c = world.coordinator()
        return .init(
          coordinator: c,
          runtime: OnboardingRuntime(
            coordinator: c, facts: OnboardingLiveFacts(),
            inputs: .init(
              readObservedFacts: { AnyHashable(0) }, downloadSnapshot: { nil },
              downloadsFinished: { false }, sampleAppleIntelligence: { .available },
              recheckAppleIntelligence: {}, now: { .now },
              // deadline-fallback: timers wait until stop() cancels them.
              sleep: { _ in try? await Task.sleep(for: .seconds(3600)) },
              pollInterval: .seconds(3600))))
      }
      let door = DevControlOnboarding(
        setupSession: setupSession,
        checkpointData: { nil }, legacyState: { world.legacy })
      _ = door.begin()
      #expect(progress.isInFlight)
      let started = progress.sessionStart
      _ = door.reset()  // a reset of a live visit never rewinds it
      #expect(progress.sessionStart == started)
      setupSession.stop(reason: "app_quit")
      #expect(!progress.isInFlight)
      _ = door.stop()  // close after quit: no second abandon, nothing in flight
      #expect(progress.isInFlight == false)

      _ = door.begin()
      #expect(progress.isInFlight)
      setupSession.complete()
      #expect(!progress.isInFlight)
    }

    @Test("ordinary close ends the visit and reopens the same flow with a fresh window")
    func closeAndReopenKeepFlow() throws {
      let progress = OnboardingProgress()
      let world = OnboardingCoordinatorTests.World()
      let setupSession = SetupSession(progress: progress) { _ in
        let coordinator = world.coordinator()
        return .init(
          coordinator: coordinator,
          runtime: OnboardingRuntime(
            coordinator: coordinator, facts: OnboardingLiveFacts(),
            inputs: .init(
              readObservedFacts: { AnyHashable(0) }, downloadSnapshot: { nil },
              downloadsFinished: { false }, sampleAppleIntelligence: { .available },
              recheckAppleIntelligence: {}, now: { .now },
              // deadline-fallback: timers wait until stop() cancels them.
              sleep: { _ in try? await Task.sleep(for: .seconds(3600)) },
              pollInterval: .seconds(3600))),
          screenSources: SetupScreenSources(practiceProgress: SetupPracticeProgress()))
      }
      defer { setupSession.stop(reason: "app_quit") }
      #expect(setupSession.components == nil)
      #expect(setupSession.begin())
      #expect(!progress.isInFlight)
      let components = try #require(setupSession.components)
      let practice = try #require(components.screenSources.practiceProgress)
      components.coordinator.send(.next)
      practice.text = "Practice draft"
      setupSession.present()
      #expect(progress.isInFlight)
      let model = try #require(setupSession.presenter.screenModel)
      let window = try #require(
        NSApp.windows.first {
          $0.identifier?.rawValue == "onboarding" && $0.isVisible
        })
      setupSession.present()
      #expect(setupSession.presenter.screenModel === model)
      window.close()
      #expect(!progress.isInFlight)
      #expect(setupSession.presenter.screenModel == nil && components.coordinator.onChange == nil)
      #expect(components.runtime.isRunning && components.coordinator.state.step == .language)
      #expect(practice.text == "Practice draft")

      setupSession.present()
      #expect(progress.isInFlight)
      #expect(setupSession.presenter.screenModel !== model)
      #expect(setupSession.components?.coordinator === components.coordinator)
      #expect(setupSession.components?.screenSources.practiceProgress === practice)
      setupSession.reset()
      #expect(practice.text.isEmpty && components.coordinator.state.step == .welcome)
    }

    @Test("a session's screen rows exist only while its own visit is in flight")
    func sessionScreenRowsFollowOwnership() {
      let progress = OnboardingProgress()
      var rows: [String] = []
      func door(_ world: OnboardingCoordinatorTests.World) -> DevControlOnboarding {
        DevControlOnboarding(
          setupSession: SetupSession(progress: progress) { door in
            let c = world.coordinator()
            let recorder = OnboardingTelemetryObserverTests.Recorder()
            var inputs = recorder.observerInputs()
            inputs.visitStart = { progress.isInFlight ? progress.sessionStart : nil }
            inputs.visitOwned = { [weak door] in door?.ownsVisit ?? false }
            inputs.emitScreenViewed = { step, _, _ in rows.append(step) }
            let telemetry = OnboardingTelemetryObserver(inputs: inputs)
            return .init(
              coordinator: c,
              runtime: OnboardingRuntime(
                coordinator: c, facts: OnboardingLiveFacts(),
                inputs: .init(
                  readObservedFacts: { AnyHashable(0) }, downloadSnapshot: { nil },
                  downloadsFinished: { false }, sampleAppleIntelligence: { .available },
                  recheckAppleIntelligence: {}, now: { .now },
                  // deadline-fallback: timers wait until stop() cancels them.
                  sleep: { _ in try? await Task.sleep(for: .seconds(3600)) },
                  pollInterval: .seconds(3600))),
              telemetry: telemetry)
          },
          checkpointData: { nil }, legacyState: { world.legacy })
      }
      let world = OnboardingCoordinatorTests.World()
      let d = door(world)
      _ = d.begin()
      d.session?.telemetry?.screenPresented(.welcome, resumed: false)
      _ = d.stop()
      d.session?.telemetry?.screenPresented(.language, resumed: false)
      #expect(rows == ["welcome"])

      let completed = OnboardingCoordinatorTests.World()
      completed.legacy = .completed
      let c = door(completed)
      _ = c.begin()  // a completed install opens nothing and begins no visit
      c.session?.telemetry?.screenPresented(.welcome, resumed: false)
      #expect(rows == ["welcome"] && progress.isInFlight == false)
    }

  }
#endif
