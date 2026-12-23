import EnviousWisprAudio
import EnviousWisprServices
import Foundation
import Observation
import Testing
import os

@testable import EnviousWisprAppKit
import EnviousWisprAppKitTestSupport

/// The Settings search field's behaviour (#3482 plan §3.3, §3.4). When this fails, typing in
/// Settings search shows a stale or wrong selection, Return opens something the person cannot
/// see, or a closed search comes back on its own.
@MainActor
@Suite("Settings search field model (#3482)", .tags(.productOutcome, .localParallel))
struct SettingsSearchModelTests {
  @Test("the result list never runs past the window: at most eight rows, else the room left")
  func listHeightFitsTheWindow() {
    let eightRows = SettingsSearchPanel.rowHeight * SettingsSearchPanel.visibleRows
    #expect(SettingsSearchPanel.listHeight(available: .infinity) == eightRows)
    #expect(SettingsSearchPanel.listHeight(available: 1_000) == eightRows)
    // The smallest window (750 x 440) leaves less than eight rows under the field; uncapped, the
    // list ran about 123 pt past the window's bottom edge (live UAT, 2026-10-07).
    #expect(SettingsSearchPanel.listHeight(available: 287) == 285)
    #expect(SettingsSearchPanel.listHeight(available: 0) == 0)
  }

  static let index = Result { try SettingsSearchMatchingTests.index("en", preferred: ["en-US"]) }

  @MainActor @Observable final class SpokenLog { var lines: [String] = [] }
  @MainActor final class FinishedLog { var rows: [SettingsSearchFinished] = [] }

  /// A model on the real index; announcements are collected, not spoken.
  static func model(spoken: SpokenLog = SpokenLog()) throws -> SettingsSearchModel {
    let ready = try Self.index.get()
    return SettingsSearchModel(
      loadIndex: { ready }, announce: { spoken.lines.append($0) },
      announcementDelay: .milliseconds(20))
  }

  /// Waits for `condition` to hold, woken by the Observation changes it reads; false at the
  /// deadline. The deadline only bounds the wait and never feeds an assertion.
  static func waitUntil(
    seconds: Double = 5, _ condition: @escaping @MainActor () -> Bool
  ) async -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    while !condition() {
      if ContinuousClock.now >= deadline { return false }
      await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
        let once = ResumeOnce(continuation)
        withObservationTracking {
          _ = condition()
        } onChange: {
          Task { @MainActor in once.resume() }
        }
        if condition() { once.resume() }
        Task {
          try? await Task.sleep(until: deadline)  // deadline-fallback: bounds a signal wait
          once.resume()
        }
      }
    }
    return true
  }

  /// The full index has arrived (or title-only fallback) and any in-flight word search finished.
  static func ready(_ model: SettingsSearchModel) async -> Bool {
    await waitUntil {
      let indexDone: Bool
      switch model.indexState {
      case .ready, .titleOnly: indexDone = true
      case .notLoaded, .preparingTitles, .loading: indexDone = false
      }
      return indexDone && !model.isWordSearchPending
    }
  }

  /// The title-only index has been built (#4772): it answers, or the full index replaced it.
  static func titlesReady(_ model: SettingsSearchModel) async -> Bool {
    await waitUntil { model.answeringIndex != nil }
  }

  /// Opens the window's search as the window does, then waits for the title-only index, so a
  /// following search answers before `setQuery` returns (#3545 T8 behaviour once prepared).
  static func prepared(_ model: SettingsSearchModel) async -> Bool {
    model.prepareIndex()
    return await titlesReady(model)
  }

  @Test("the waiter gives up at its deadline when nothing changes")
  func waiterDeadline() async {
    let started = ContinuousClock.now
    #expect(await Self.waitUntil(seconds: 0.05) { false } == false)
    #expect(ContinuousClock.now - started < .seconds(4), "the waiter ignored its deadline")
  }

  @Test("typing opens the panel with the top match selected; clearing the text closes it")
  func typingAndClearing() async throws {
    let model = try Self.model()
    model.setQuery("mic")
    #expect(await Self.ready(model))
    #expect(model.isPanelPresented)
    #expect(model.results.first?.entryID == "inputDevice")
    #expect(model.selectedEntryID == "inputDevice")
    model.setQuery("")
    #expect(model.isPanelPresented == false)
    #expect(model.results.isEmpty)
    #expect(model.selectedEntryID == nil)
  }

  @Test(
    "a search for \"shortcut\" offers the recording shortcut first, from titles and from words (#5406)",
    arguments: ["Shortcut ", "shortcuts"])
  func shortcutFindsTheRecordingShortcut(query: String) async throws {
    let expected = [SettingsMapID.recordKeybind, .quickAddShortcut].map(\.rawValue)
    let gate = AsyncGate()
    let model = Self.gatedModel(
      gate, titles: Self.fixture([(.quickAddShortcut, "Keyboard shortcut")]),
      full: try Self.index.get())
    #expect(await Self.prepared(model))
    model.setQuery(query)
    #expect(await Self.waitUntil { !model.results.isEmpty })
    #expect(model.results.map(\.entryID) == expected, "answered from titles")
    #expect(model.requestForSelection()?.entryID == expected[0])
    await gate.open()
    #expect(await Self.ready(model))
    #expect(model.results.first?.entryID == expected[0], "answered from words")
    #expect(model.requestForSelection()?.entryID == expected[0])
    #expect(model.results.filter { $0.entryID == expected[0] }.count == 1)
    #expect(model.results.contains { $0.entryID == expected[1] })
  }

  @Test("arrow keys move the selection; a new search starts at its top match")
  func selectionFollowsTheUser() async throws {
    let model = try Self.model()
    model.setQuery("mic")
    #expect(await Self.ready(model))
    let second = try #require(model.results.dropFirst().first?.entryID)
    model.moveSelection(by: 1)
    #expect(model.selectedEntryID == second)
    model.moveSelection(by: -5)
    #expect(model.selectedEntryID == model.results.first?.entryID, "Up stops at the top")
    model.moveSelection(by: 1)
    model.setQuery("dock")
    #expect(await Self.waitUntil { !model.results.isEmpty })
    #expect(model.selectedEntryID == model.results.first?.entryID)
  }

  @Test("Return chooses only a result the panel is showing")
  func returnNeverChoosesAHiddenResult() async throws {
    let model = try Self.model()
    model.setQuery("dock")
    #expect(await Self.ready(model))
    #expect(model.requestForSelection()?.entryID == "showInDock")
    model.dismissPanel()
    #expect(model.requestForSelection() == nil, "Return chose a result behind a closed panel")
    #expect(model.request(for: "showInDock") == nil)
    model.reopenPanel()
    #expect(model.requestForSelection()?.entryID == "showInDock")
    #expect(model.request(for: "notAResult") == nil)
  }

  @Test("#5230: a permission action is offered only while its button is on the Permissions page")
  func permissionActionsFollowTheirButtons() {
    typealias Page = PermissionsPageControls
    #expect(Page.accessibility(resolved: true, access: .full, problem: nil) == .granted)
    #expect(Page.accessibility(resolved: true, access: .full, problem: .stuckWillRestart) == .fixNow)
    #expect(Page.accessibility(resolved: true, access: .full, problem: .stuckOpensSettings) == .fixNow)
    #expect(Page.accessibility(resolved: false, access: .denied, problem: .notAllowed) == .openSystemSettings)
    #expect(Page.accessibility(resolved: nil, access: nil, problem: nil) == .openSystemSettings)
    // #4923: Choose Apps shows the repair box; a pending posting answer is Checking, never
    // Allowed; with the posting check off (no classification) the row is as before.
    #expect(Page.accessibility(resolved: true, access: .limited, problem: .limited) == .chooseAppsRepair)
    // #5625: mid-repair the box stays while access reads off or pending.
    for access in [PermissionsService.AccessibilityAccess.denied, .pending] {
      #expect(
        Page.accessibility(
          resolved: false, access: access, problem: .notAllowed, repairUnderway: true)
          == .chooseAppsRepair)
    }
    // #5647: a restart on its way shows the box with no button, so search hides the entry.
    #expect(
      Page.accessibility(
        resolved: true, access: .limited, problem: .limited, repairUnderway: true,
        restartPending: true) == .restartPending)
    #expect(Page.accessibility(resolved: true, access: .pending, problem: nil) == .checking)
    #expect(Page.accessibility(resolved: nil, access: .pending, problem: nil) == .checking)
    #expect(Page.accessibility(resolved: true, access: .pending, problem: .stuckWillRestart) == .checking)
    #expect(Page.accessibility(resolved: true, access: nil, problem: nil) == .granted)
    #expect(!Page.microphoneRequestShown(.authorized))
    #expect(Page.microphoneRequestShown(.denied) && Page.microphoneRequestShown(.notDetermined))
    #expect(Page.microphoneRequestShown(nil))
    // #5470: a device profile's block has no button to offer, so search hides it too.
    #expect(Page.microphoneRequestShown(.restricted) == false)
    #expect(Page.hiddenSearchEntries(accessibility: .openSystemSettings, microphoneRequestShown: true).isEmpty)
    #expect(
      Page.hiddenSearchEntries(accessibility: .granted, microphoneRequestShown: false)
        == [.permissionAccessibilityOpenSettings, .permissionMicrophoneRequest])
    // A new permission-gated map entry must get a projection here, or this fails.
    #expect(
      Page.hiddenSearchEntries(accessibility: .granted, microphoneRequestShown: false)
        == Set(SettingsMap.nodes.filter { $0.visibility == .permissionState }.map(\.id)))
    #expect(
      Page.hiddenSearchEntries(accessibility: .fixNow, microphoneRequestShown: true)
        == [.permissionAccessibilityOpenSettings])
    // The repair box's "Open Settings" opens the same pane, so search keeps the entry; Checking
    // draws no button.
    #expect(Page.hiddenSearchEntries(accessibility: .chooseAppsRepair, microphoneRequestShown: true).isEmpty)
    #expect(
      Page.hiddenSearchEntries(accessibility: .restartPending, microphoneRequestShown: true)
        == [.permissionAccessibilityOpenSettings])
    #expect(
      Page.hiddenSearchEntries(accessibility: .checking, microphoneRequestShown: true)
        == [.permissionAccessibilityOpenSettings])
  }

  @Test("#5470: both Permissions pages draw each permission state the same way")
  func permissionRowStates() {
    typealias Page = PermissionsPageControls
    #expect(Page.microphone(.authorized) == .granted)
    #expect(Page.microphone(.notDetermined) == .request)
    #expect(Page.microphone(nil) == .request)
    #expect(Page.microphone(.denied) == .denied)
    #expect(Page.microphone(.restricted) == .unavailable)
    #expect(Page.calendar(.granted) == .granted)
    #expect(Page.calendar(.notAsked) == .request)
    #expect(Page.calendar(.denied) == .denied)
    #expect(Page.calendar(.unavailable) == .unavailable)
    // Call sound: an unknown answer is never Allowed; a Mac that cannot ask sends people to
    // System Settings; the plain lines win over macOS's answer.
    #expect(Page.callSound(supported: true, captureOn: true, canAsk: true, status: .granted) == .granted)
    #expect(Page.callSound(supported: true, captureOn: true, canAsk: true, status: .denied) == .denied)
    #expect(Page.callSound(supported: true, captureOn: true, canAsk: true, status: .unknown) == .request)
    #expect(Page.callSound(supported: true, captureOn: true, canAsk: true, status: nil) == .request)
    #expect(Page.callSound(supported: true, captureOn: true, canAsk: false, status: .unknown) == .cannotAsk)
    #expect(Page.callSound(supported: true, captureOn: false, canAsk: true, status: .denied) == .notUsed)
    #expect(Page.callSound(supported: false, captureOn: true, canAsk: true, status: .granted) == .olderMac)
  }

  @Test("#5230: a hidden entry is never listed, and Return cannot choose it")
  func hiddenEntriesAreLeftOut() async throws {
    let id = SettingsMapID.permissionAccessibilityOpenSettings.rawValue
    let shown = try Self.model()
    shown.setQuery("open system settings")
    #expect(await Self.ready(shown))
    #expect(shown.requestForSelection()?.entryID == id, "control: the entry leads this query")
    let hidden = try Self.model()
    hidden.hiddenEntries = { [.permissionAccessibilityOpenSettings] }
    hidden.setQuery("open system settings")
    #expect(await Self.ready(hidden))
    #expect(!hidden.results.contains { $0.entryID == id })
    #expect(hidden.requestForSelection()?.entryID != id)
    #expect(hidden.request(for: id) == nil)
    // A permission change under the open search, then one while the panel is closed.
    hidden.hiddenEntries = { [] }
    hidden.permissionVisibilityChanged()
    #expect(hidden.submit()?.entryID == id)
    // Hidden again before the window's change callback runs: still listed, never chosen.
    hidden.hiddenEntries = { [.permissionAccessibilityOpenSettings] }
    #expect(hidden.results.contains { $0.entryID == id })
    #expect(hidden.request(for: id) == nil)
    #expect(hidden.submit() == nil)
    hidden.hiddenEntries = { [] }
    hidden.dismissPanel()
    hidden.hiddenEntries = { [.permissionAccessibilityOpenSettings] }
    hidden.reopenPanel()
    #expect(!hidden.results.contains { $0.entryID == id })
    #expect(hidden.submit()?.entryID != id)
  }

  @Test("an outside click closes the panel but keeps the search; reset clears everything")
  func dismissKeepsResetClears() async throws {
    let model = try Self.model()
    model.setQuery("dark")
    #expect(await Self.ready(model))
    let results = model.results.map(\.entryID)
    model.dismissPanel()
    #expect(model.isPanelPresented == false)
    #expect(model.query == "dark")
    #expect(model.results.map(\.entryID) == results)
    let generation = model.generation
    model.reset()
    #expect(model.query.isEmpty && model.results.isEmpty && model.selectedEntryID == nil)
    #expect(model.isPanelPresented == false)
    #expect(model.generation > generation)
    model.reopenPanel()
    #expect(model.isPanelPresented == false, "an empty search reopened")
  }

  /// A small index whose answers the test controls: each place found by its one title word.
  static func fixture(_ rows: [(SettingsMapID, String)]) -> SettingsSearchIndex {
    let documents = rows.map { id, title in
      SettingsSearchIndex.Document(
        id: id.rawValue, kind: .setting, parentID: nil, titles: ["en": title], descriptions: [:],
        context: [:], bias: 0)
    }
    return SettingsSearchIndex(
      documents: documents, blocks: [:], appLanguage: "en", interface: ["en"], languages: ["en"],
      stop: [], markers: [])
  }

  /// A model that answers from `titles` at once and from `full` once `gate` opens; counts how
  /// often the full index is asked for.
  static func gatedModel(
    _ gate: AsyncGate, loads: LoadCounter = LoadCounter(),
    titles: SettingsSearchIndex, full: SettingsSearchIndex?,
    usageMetricsOn: @escaping @MainActor () -> Bool = { false },
    emitFinished: @escaping @MainActor (SettingsSearchFinished) -> Void = { _ in }
  ) -> SettingsSearchModel {
    SettingsSearchModel(
      loadIndex: {
        await loads.count()
        await gate.wait()
        return full
      }, titleIndex: { titles }, usageMetricsOn: usageMetricsOn, emitFinished: emitFinished,
      announce: { _ in }, announcementDelay: .milliseconds(20))
  }

  // #3545 T8. Replaces #3482's "a search typed while the index loads ... never 'no results'
  // first": the panel now answers from titles at once instead of showing nothing while the full
  // index loads, so an unmatched search says "No settings match" from its title-only answer.
  @Test(
    "a search typed while the full index loads is answered from titles; the full index reruns the current one"
  )
  func titleAnswersWhileLoading() async throws {
    let gate = AsyncGate()
    let loads = LoadCounter()
    let model = Self.gatedModel(
      gate, loads: loads,
      titles: Self.fixture([(.theme, "alpha"), (.inputDevice, "beta")]),
      full: Self.fixture([(.showInDock, "beta")]))
    #expect(await Self.prepared(model))
    model.setQuery("alpha")
    // Pending: panel is presented, empty while scoring off-main, and Return selects nothing.
    #expect(model.isPanelPresented)
    #expect(model.results.isEmpty)
    #expect(model.showsPanel == false)
    #expect(model.requestForSelection() == nil)
    #expect(await Self.waitUntil { model.results.map(\.entryID) == ["theme"] })
    #expect(model.selectedEntryID == "theme")
    #expect(model.requestForSelection()?.entryID == "theme")
    if case .loading = model.indexState {
    } else {
      Issue.record("not answering from titles: \(model.indexState)")
    }
    // A later search during the same load also answers off-main, from titles.
    model.setQuery("beta")
    #expect(await Self.waitUntil { model.results.map(\.entryID) == ["inputDevice"] })
    model.setQuery("zzqx")
    #expect(await Self.waitUntil { model.showsNoResults }, "a blank panel while the full index loads")
    #expect(model.results.isEmpty)
    model.setQuery("beta")
    #expect(await Self.waitUntil { model.results.map(\.entryID) == ["inputDevice"] })
    await gate.open()
    #expect(await Self.waitUntil { model.results.map(\.entryID) == ["inputDevice", "showInDock"] })
    #expect(await loads.value == 1, "the full index was loaded more than once")
    // The full index answers "alpha" with nothing: it really replaced the title index.
    model.setQuery("alpha")
    #expect(await Self.ready(model))
    #expect(model.results.isEmpty)
  }

  /// A model whose title-only build `titles` holds open and whose full index waits for `fullGate`.
  static func heldModel(
    _ titles: HeldTitleBuild, fullGate: AsyncGate, full: SettingsSearchIndex?,
    usageMetricsOn: @escaping @MainActor () -> Bool = { false },
    emitFinished: @escaping @MainActor (SettingsSearchFinished) -> Void = { _ in }
  ) -> SettingsSearchModel {
    SettingsSearchModel(
      loadIndex: {
        await fullGate.wait()
        return full
      }, titleIndex: titles.builder, usageMetricsOn: usageMetricsOn, emitFinished: emitFinished,
      announce: { _ in }, announcementDelay: .milliseconds(20))
  }

  // #4772: on a Mac that lists German, building the title index on the first keystroke froze the
  // Settings window for 1.6 s (2 s or more in production, ENVIOUSWISPR-92).
  @Test("the first keystroke never waits for the title index, which is built off the main thread")
  func firstKeystrokeNeverBuildsOnMain() async {
    let titles = HeldTitleBuild(Self.fixture([(.theme, "alpha")]))
    let fullGate = AsyncGate()
    let model = Self.heldModel(titles, fullGate: fullGate, full: nil)
    model.setQuery("alpha")
    // setQuery returned without an answer: the panel is open, empty, and never says "no match".
    #expect(model.isPanelPresented)
    #expect(model.results.isEmpty, "the title index was built inside the keystroke")
    #expect(model.showsNoResults == false)
    #expect(model.showsPanel == false, "an empty dropdown would swallow clicks on the window")
    #expect(model.submit() == nil)
    titles.release()
    #expect(await Self.waitUntil { model.results.map(\.entryID) == ["theme"] })
    #expect(model.showsPanel)
    #expect(titles.calls == [false], "title builds by thread (true = main): \(titles.calls)")
    await fullGate.open()
    #expect(await Self.ready(model))
  }

  @Test("the title index answers the search on screen when it arrives, and a cleared one stays cleared")
  func titlesAnswerTheLiveQuery() async {
    let titles = HeldTitleBuild(Self.fixture([(.theme, "alpha"), (.inputDevice, "beta")]))
    let fullGate = AsyncGate()
    let model = Self.heldModel(titles, fullGate: fullGate, full: nil)
    model.setQuery("alpha")
    model.setQuery("beta")
    titles.release()
    #expect(await Self.waitUntil { !model.results.isEmpty })
    #expect(model.results.map(\.entryID) == ["inputDevice"])
    await fullGate.open()
    #expect(await Self.ready(model))

    let clearedTitles = HeldTitleBuild(Self.fixture([(.theme, "alpha")]))
    let clearedGate = AsyncGate()
    let cleared = Self.heldModel(clearedTitles, fullGate: clearedGate, full: nil)
    cleared.setQuery("alpha")
    cleared.setQuery("   ")
    clearedTitles.release()
    #expect(await Self.titlesReady(cleared))
    if case .loading = cleared.indexState {
    } else {
      Issue.record("expected the title index answering while the full index waits: \(cleared.indexState)")
    }
    #expect(cleared.results.isEmpty, "a cleared search was answered: \(cleared.results)")
    #expect(cleared.isPanelPresented == false)
    #expect(cleared.fullIndexRequested == false, "the full index loaded with no search on screen")
    await clearedGate.open()
  }

  @Test("a search that ends before any answer is abandoned, without its text, never zero results")
  func searchEndedBeforeAnyAnswerIsAbandoned() async {
    let titles = HeldTitleBuild(Self.fixture([(.theme, "alpha")]))
    let fullGate = AsyncGate()
    let finished = FinishedLog()
    let model = Self.heldModel(
      titles, fullGate: fullGate, full: nil, usageMetricsOn: { true },
      emitFinished: { finished.rows.append($0) })
    model.setQuery("zzqx")
    model.reset(endedBy: .escape)
    #expect(finished.rows.map(\.outcome) == [.abandoned])
    #expect(finished.rows.first?.query == nil, "an unanswered search sent its text")
    titles.release()
    #expect(await Self.titlesReady(model))
    await fullGate.open()
  }

  @Test("opening the window builds the title index before typing, so the first search answers at once")
  func preparedWindowAnswersAtOnce() async {
    let titles = HeldTitleBuild(Self.fixture([(.theme, "alpha")]))
    let fullGate = AsyncGate()
    let model = Self.heldModel(titles, fullGate: fullGate, full: nil)
    model.prepareIndex()
    model.prepareIndex()
    titles.release()
    #expect(await Self.titlesReady(model))
    if case .loading = model.indexState {
    } else {
      Issue.record("expected the title index answering while the full index waits: \(model.indexState)")
    }
    model.setQuery("alpha")
    #expect(await Self.waitUntil { model.results.map(\.entryID) == ["theme"] }, "the prepared window never answered")
    #expect(titles.calls == [false], "the title index was built more than once or on main")
    await fullGate.open()
    #expect(await Self.ready(model))
  }

  @Test("leaving the search before its index exists closes the waiting dropdown and keeps the search")
  func focusLeavingClosesAWaitingDropdown() async {
    let titles = HeldTitleBuild(Self.fixture([(.theme, "alpha")]))
    let fullGate = AsyncGate()
    let model = Self.heldModel(titles, fullGate: fullGate, full: nil)
    model.setQuery("alpha")
    model.searchFocusLeft()
    #expect(model.isPanelPresented == false)
    titles.release()
    #expect(await Self.waitUntil { model.results.map(\.entryID) == ["theme"] })
    #expect(model.showsPanel == false, "the dropdown appeared after focus had moved on")
    #expect(model.query == "alpha")
    model.reopenPanel()
    #expect(model.showsPanel, "Cmd+F did not bring the kept search back")
    // A showing dropdown keeps focus in the search: leaving focus does not close it.
    model.searchFocusLeft()
    #expect(model.showsPanel)
    await fullGate.open()
    #expect(await Self.ready(model))
  }

  @Test("opening the window without searching never loads the full index")
  func openingWithoutSearchingLoadsOnlyTitles() async {
    let loads = LoadCounter()
    let gate = AsyncGate()
    let model = Self.gatedModel(
      gate, loads: loads, titles: Self.fixture([(.theme, "alpha")]),
      full: Self.fixture([(.showInDock, "alpha")]))
    #expect(await Self.prepared(model))
    model.setQuery("   ")
    #expect(model.fullIndexRequested == false, "the full index loaded with no search on screen")
    model.setQuery("alpha")
    #expect(await Self.waitUntil { model.results.map(\.entryID) == ["theme"] })
    await gate.open()
    #expect(await Self.waitUntil { model.results.map(\.entryID) == ["theme", "showInDock"] })
    #expect(await loads.value == 1)
  }

  // #5406: a click in the field or Command-F says a search comes, so its data loads then.
  @Test("clicking the search field loads the full index once, also before the titles are built")
  func clickingTheFieldLoadsTheFullIndex() async {
    let loads = LoadCounter()
    let gate = AsyncGate()
    await gate.open()
    let model = Self.gatedModel(
      gate, loads: loads, titles: Self.fixture([(.theme, "alpha")]),
      full: Self.fixture([(.showInDock, "alpha")]))
    model.prepareForSearch()
    model.prepareForSearch()
    #expect(await Self.ready(model), "\(model.indexState)")
    #expect(await loads.value == 1)
    #expect(model.isPanelPresented == false && model.results.isEmpty)
    model.setQuery("alpha")
    #expect(await Self.waitUntil { model.results.map(\.entryID) == ["showInDock"] })
  }

  @Test("rows on screen keep their place; later places go below them, up to the cap")
  func shownRowsKeepTheirPlace() {
    func row(_ id: String) -> SettingsSearchResult {
      SettingsSearchResult(entryID: id, kind: .setting, coverage: 0, score: 0, hint: nil)
    }
    let kept = SettingsSearchModel.keepingShownRows(
      [row("b"), row("a")], adding: [row("c"), row("a"), row("d"), row("b")])
    #expect(kept.map(\.entryID) == ["b", "a", "c", "d"])
    let many = (0..<40).map { row("n\($0)") }
    #expect(SettingsSearchModel.keepingShownRows([row("b")], adding: many).count == 30)
  }

  @Test("the full index keeps a selection the person moved, and never reopens or revives a search")
  func swapKeepsThePersonsState() async throws {
    // Titles answer A then B; the person moves to B. The full index ranks C first; the rows on
    // screen stay where they are and C goes below them (#5406).
    let gate = AsyncGate()
    let model = Self.gatedModel(
      gate, titles: Self.fixture([(.theme, "gamma"), (.inputDevice, "gamma")]),
      full: Self.fixture([(.showInDock, "gamma"), (.theme, "gamma"), (.inputDevice, "gamma")]))
    #expect(await Self.prepared(model))
    model.setQuery("gamma")
    #expect(await Self.waitUntil { model.results.map(\.entryID) == ["theme", "inputDevice"] })
    model.moveSelection(by: 1)
    #expect(model.selectedEntryID == "inputDevice")
    await gate.open()
    #expect(
      await Self.waitUntil {
        model.results.map(\.entryID) == ["theme", "inputDevice", "showInDock"]
      }, "\(model.results.map(\.entryID))")
    #expect(
      model.selectedEntryID == "inputDevice", "the full index took back the person's selection")

    // A closed panel stays closed when the full index arrives.
    let closedGate = AsyncGate()
    let closed = Self.gatedModel(
      closedGate, titles: Self.fixture([(.theme, "beta")]),
      full: Self.fixture([(.showInDock, "beta")]))
    #expect(await Self.prepared(closed))
    closed.setQuery("beta")
    closed.dismissPanel()
    await closedGate.open()
    #expect(await Self.waitUntil { closed.results.first?.entryID == "showInDock" })
    #expect(closed.isPanelPresented == false, "the full index reopened a closed panel")
    #expect(closed.query == "beta")

    // A search cleared while loading stays cleared.
    let resetGate = AsyncGate()
    let reset = Self.gatedModel(
      resetGate, titles: Self.fixture([(.theme, "beta")]),
      full: Self.fixture([(.showInDock, "beta")]))
    #expect(await Self.prepared(reset))
    reset.setQuery("beta")
    reset.reset()
    await resetGate.open()
    #expect(await Self.ready(reset))
    #expect(reset.query.isEmpty && reset.results.isEmpty && reset.isPanelPresented == false)
  }

  /// A folder that loads as a bundle holding `vocabulary` as the search vocabulary resource.
  static func vocabularyBundle(_ vocabulary: Data) throws -> URL {
    let folder = TestTemporaryDirectory.url
      .appendingPathComponent("settings-search-vocabulary-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try vocabulary.write(
      to: folder.appendingPathComponent("\(SettingsSearchVocabulary.resourceName).json"))
    return folder
  }

  // #3545 T9: the file goes through the production index loader, not a stubbed nil.
  @Test(
    "a vocabulary file that cannot be used leaves search answering by title, and the attempt final")
  func unusableVocabularyKeepsTitleSearch() async throws {
    let folder = try Self.vocabularyBundle(Data("{\"schema\": \"settings-search-voc".utf8))
    defer { try? FileManager.default.removeItem(at: folder) }
    let bundle = try #require(Bundle(url: folder))
    #expect(
      SettingsSearchVocabulary.resourceURL(bundle: bundle) != nil,
      "the fixture bundle has no resource")
    guard
      case .failure(.invalid(let problems)) = SettingsSearchIndex.load(
        appLanguage: "en", preferredLanguages: ["en-US"], bundle: bundle)
    else {
      Issue.record("an undecodable file must fail the full index")
      return
    }
    #expect(problems.count == 1 && problems[0].hasPrefix("not JSON"), "\(problems)")

    let finished = FinishedLog()
    let gate = AsyncGate()
    // Bound here: the title build runs off the main actor (#4772) and cannot read the suite.
    let copy = Self.builtCatalogWithLabels
    let model = SettingsSearchModel(
      loadIndex: {
        await gate.wait()
        return try? SettingsSearchIndex.load(
          appLanguage: "en", preferredLanguages: ["en-US"], bundle: Bundle(url: folder) ?? .main
        ).get()
      },
      titleIndex: {
        SettingsSearchIndex.titleOnly(
          appLanguage: "en", preferredLanguages: ["en-US"], copy: copy)
      },
      usageMetricsOn: { true }, emitFinished: { finished.rows.append($0) }, announce: { _ in },
      announcementDelay: .milliseconds(20))
    #expect(await Self.prepared(model))
    model.setQuery("zzqx")
    #expect(model.attempt?.meaningPending == true, "titles answer while the full index loads")
    await gate.open()
    #expect(await Self.ready(model))
    if case .titleOnly = model.indexState {
    } else {
      Issue.record("expected title-only: \(model.indexState)")
    }
    #expect(model.attempt?.meaningPending == false, "the title-only answer is final now")
    #expect(model.showsNoResults)
    model.setQuery("theme")
    #expect(await Self.waitUntil { model.results.first?.entryID == "theme" }, "\(model.results.map(\.entryID))")
    model.setQuery("zzqx")
    #expect(await Self.waitUntil { model.showsNoResults })
    model.reset(endedBy: .escape)
    #expect(finished.rows.map(\.outcome) == [.zeroResults])
  }

  @Test("the title-only index holds every searchable place and builds quickly enough to measure")
  func titleIndexCoversTheCatalog() {
    let started = ContinuousClock.now
    let index = SettingsSearchIndex.titleOnly(appLanguage: "en", preferredLanguages: ["en-US"])
    let elapsed = started.duration(to: .now)
    #expect(index.places.count == SettingsSearchCatalog.entries.count)
    #expect(index.places.allSatisfy { !$0.visibleTitle.isEmpty }, "a place with no title words")
    print("TITLE-INDEX places=\(index.places.count) build=\(elapsed)")
  }

  /// The built app's English and German text, whatever language this test process runs in.
  static let builtCatalogWithLabels: SettingsSearchIndex.Copy = {
    var copy = SettingsSearchMatchingTests.builtCatalog
    copy.dynamicLabel = { id, language in
      SettingsSearchPresentation.dynamicTitleResource(of: id).flatMap {
        try? SettingsMapExportTests.resolve($0, language)
      }
    }
    return copy
  }()

  @Test("a German window's title index names run-time places in German and in English")
  func titleIndexLabelsFollowTheLanguage() throws {
    let german = SettingsSearchIndex.titleOnly(
      appLanguage: "de", preferredLanguages: ["de-DE", "en-US"], copy: Self.builtCatalogWithLabels)
    let english = SettingsSearchIndex.titleOnly(
      appLanguage: "en", preferredLanguages: ["en-US"], copy: Self.builtCatalogWithLabels)
    let id = SettingsMapID.currentEngineSection.rawValue
    let de = try #require(german.places.first { $0.id == id })
    let en = try #require(english.places.first { $0.id == id })
    #expect(de.visibleTitle["sprachmodell"] != nil, "German label missing: \(de.visibleTitle)")
    #expect(
      de.otherTitle["speech"] != nil, "English label missing under German: \(de.otherTitle)")
    #expect(en.visibleTitle["speech"] != nil, "English label missing: \(en.visibleTitle)")
    #expect(en.visibleTitle["sprachmodell"] == nil)
    // A German search finds it by its German name.
    #expect(german.results(for: "aktuelles sprachmodell").first?.entryID == id)
  }

  @Test("nothing matching shows no results once the search is finished")
  func noResults() async throws {
    let model = try Self.model()
    model.setQuery("zzqx")
    #expect(await Self.ready(model))
    #expect(model.showsNoResults)
    #expect(model.meaningPass == .skipped)
  }

  @Test("the result count is spoken after typing pauses, and only for the current search")
  func announcement() async throws {
    let spoken = SpokenLog()
    let model = try Self.model(spoken: spoken)
    model.setQuery("dock")
    #expect(await Self.ready(model))
    model.setQuery("dar")
    model.setQuery("dark")
    #expect(await Self.waitUntil { spoken.lines.count >= 1 })
    #expect(spoken.lines == [SettingsSearchCopy.resultCount(model.results.count)])
    model.setQuery("mic")
    model.reset()
    try await Task.sleep(for: .milliseconds(150))  // test-fixture-timer: outlive the 20 ms announcement timer to show a cancelled one never speaks
    #expect(spoken.lines.count == 1, "a reset search was still announced: \(spoken.lines)")
  }

  // #3545: while the full index loads, titles answer at once, so "before any result is on screen"
  // is a search with no title match that the full index then answers. Same guard: Return opens
  // only what the panel shows.
  @Test("Return before any result is on screen opens nothing, now or later")
  func returnBeforeResults() async throws {
    let gate = AsyncGate()
    let model = Self.gatedModel(
      gate, titles: Self.fixture([(.theme, "alpha")]), full: Self.fixture([(.showInDock, "delta")]))
    #expect(await Self.prepared(model))
    model.setQuery("delta")
    #expect(model.results.isEmpty)
    #expect(model.submit() == nil, "Return opened a result nobody could see")
    await gate.open()
    #expect(await Self.waitUntil { model.results.first?.entryID == "showInDock" })
    #expect(model.submit()?.entryID == "showInDock", "a later Return opens the visible result")
  }

  @Test("every searchable place has a result title, a breadcrumb and a request")
  func everyResultCanBeShown() throws {
    for entry in SettingsSearchCatalog.entries {
      let id = try #require(SettingsMapID(rawValue: entry.id))
      _ = SettingsMap.takeRecordedFaults()
      let title = SettingsSearchPresentation.title(of: id)
      #expect(title.isEmpty == false, "\(entry.id) has no result title")
      #expect(SettingsMap.takeRecordedFaults() == [], "\(entry.id): wiring fault")
      #expect(
        SettingsSearchPresentation.breadcrumb(of: id).isEmpty == false,
        "\(entry.id) has no breadcrumb")
      #expect(SettingsSearchRequest(entryID: entry.id) != nil, "\(entry.id) cannot be opened")
    }
  }

  @Test("a choice's breadcrumb names its page and its setting")
  func breadcrumbs() throws {
    #expect(SettingsSearchPresentation.title(of: .themeDark) == "Dark")
    let crumb = SettingsSearchPresentation.breadcrumb(of: .themeDark)
    #expect(crumb.hasPrefix("App Settings"), "\(crumb)")
    #expect(crumb.hasSuffix("Theme"), "\(crumb)")
    #expect(SettingsSearchPresentation.title(of: .apiKeyReveal) == "Show key")
  }

  // MARK: - The meaning pass's deadline and recovery (#3545 T8)

  /// Place vectors for every searchable place, so a scripted pass completes: one row each.
  nonisolated static func catalogPlaces(aligned: Set<String>? = nil) -> SettingsSearchPlaceVectors {
    let ids = SettingsSearchCatalog.entries.map(\.id)
    var entries: [String: SettingsSearchPlaceVectors.EntryRows] = [:]
    for (row, id) in ids.enumerated() { entries[id] = .init(main: ["en": row], languages: [:]) }
    return SettingsSearchPlaceVectors(
      dimension: 3, rowCount: ids.count, textsSHA256: "t", entries: entries,
      rows: ids.flatMap { (aligned?.contains($0) == false ? [0, 1, 0] : [1, 0, 0]) as [Float16] })
  }

  nonisolated static func loaded(
    _ encoder: any SettingsSearchQueryEncoding = SettingsSearchMeaningWorkerTests.ScriptedEncoder(
      log: .init(initialState: [])), places: SettingsSearchPlaceVectors = catalogPlaces()
  ) -> SettingsSearchMeaningWorker.Loaded {
    .init(
      encoder: encoder, placeVectors: places,
      selfTest: SettingsSearchMeaningWorkerTests.selfTest)
  }

  /// A model on a small full index with `worker`, whose pass deadline passes only when `clock`
  /// fires. It reports every return of meaning work to `returns`. Returned with its title index
  /// built, as an open window has it (#4772): the initial `meaningPass` is `.completed`, so a search
  /// typed before any index answers would satisfy a "pass completed" wait without running a pass.
  static func meaningModel(
    _ worker: SettingsSearchMeaningWorker, clock: DeadlineClock, spoken: SpokenLog = SpokenLog(),
    returns: ReturnLog = ReturnLog()
  ) async -> SettingsSearchModel {
    let full = fixture([(.theme, "alpha")])
    let model = SettingsSearchModel(
      loadIndex: { full }, titleIndex: { full }, meaningWorker: worker,
      meaningDeadlineElapses: { await clock.wait() }, announce: { spoken.lines.append($0) },
      announcementDelay: .milliseconds(20))
    model.meaningWorkReturned = { returns.values.append($0) }
    #expect(await prepared(model), "the meaning test model's title index never arrived")
    return model
  }

  /// Clicks the field, waits until the full index and the meaning model are ready, types `query`
  /// and waits until the meaning pass for it is running and its deadline is waiting.
  static func typeWithPassRunning(
    _ model: SettingsSearchModel, _ query: String, clock: DeadlineClock
  ) async -> Bool {
    model.prepareForSearch()
    guard
      await waitUntil({
        guard case .ready = model.indexState else { return false }
        return model.meaningModel == .ready
      })
    else { return false }
    let before = await clock.registered
    model.setQuery(query)
    guard await waitUntil({ model.meaningModel == .ready && model.meaningPass == .pending }) else {
      return false
    }
    return await clock.waitForRegistration(after: before)
  }

  // Founder 2026-10-09: a search never waits for the meaning model to load; words answer, and the
  // search on screen runs again with meaning once the model is ready, however long that took.
  @Test("while the meaning model loads, words answer at once; when it is ready the search gets meaning")
  func loadNeverHoldsTheAnswer() async throws {
    let clock = DeadlineClock()
    let load = AsyncGate()
    let started = Latch()
    let calls = LoadCounter()
    let spoken = SpokenLog()
    let worker = SettingsSearchMeaningWorker {
      await calls.count()
      await started.open()
      await load.wait()
      return Self.loaded()
    }
    let model = await Self.meaningModel(worker, clock: clock, spoken: spoken)
    model.setQuery("zzqx")
    #expect(await Self.ready(model))
    #expect(await started.wait(), "the load never started")
    // Loading: the word answer is final now, nothing waits for the model.
    #expect(model.meaningModel == .loading)
    #expect(model.meaningPass == .skipped)
    #expect(model.showsNoResults)
    #expect(model.attempt?.meaningPending == false)
    #expect(await Self.waitUntil { spoken.lines == [SettingsSearchCopy.resultCount(0)] })
    model.setQuery("alpha")
    #expect(
      await Self.waitUntil { model.results.map(\.entryID) == ["theme"] && model.meaningPass == .skipped })
    // The load ends: the search on screen runs again with meaning, in the same window.
    await load.open()
    #expect(await Self.waitUntil { model.meaningPass == .completed }, "\(model.meaningPass)")
    #expect(model.meaningModel == .ready && model.query == "alpha")
    #expect(model.meaningElapsedMilliseconds != nil)
    #expect(await calls.value == 1)
    await clock.fire()
  }

  @Test("post-score work cannot replace words after its deadline")
  func scoreThatEndsLate() async throws {
    let clock = DeadlineClock()
    let returns = ReturnLog()
    // Two aligned places among orthogonal controls create an actual meaning-only result.
    // Identical vectors for every place would have no outlier and mask the final guard.
    let worker = SettingsSearchMeaningWorker {
      Self.loaded(places: Self.catalogPlaces(aligned: ["theme", "showInDock"]))
    }
    let model = await Self.meaningModel(worker, clock: clock, returns: returns)
    model.setQuery("alpha")
    #expect(await Self.waitUntil { !model.isWordSearchPending && model.meaningPass == .completed })
    #expect(model.results.contains { $0.entryID == "showInDock" && $0.coverage == 0 })
    await clock.fire()
    model.reset(endedBy: .windowClose)
    returns.values = []

    let entered = Latch()
    let gate = AsyncGate()
    model.beforeMeaningCompletionForTesting = {
      await entered.open()
      // Ignore cancellation: explicit open forces late completion.
      #expect(await gate.waitBounded())
    }
    #expect(await Self.typeWithPassRunning(model, "alpha", clock: clock))
    #expect(await entered.wait())
    // The pass still runs: no row shows before its order is known (#5406).
    #expect(model.results.isEmpty && !model.showsPanel && !model.showsNoResults)
    let words = ["theme"]
    await clock.fire()
    #expect(await Self.waitUntil { model.meaningPass == .abandoned })
    #expect(model.results.map(\.entryID) == words, "the deadline did not show the word results")
    await gate.open()
    #expect(await Self.waitUntil { returns.values.count == 1 })
    #expect(returns.values == [false])
    #expect(model.meaningPass == .abandoned)
    #expect(model.results.map(\.entryID) == words)
    #expect(model.meaningElapsedMilliseconds == nil)
    #expect(model.results.contains { $0.coverage == 0 } == false)
    model.beforeMeaningCompletionForTesting = nil
    model.reset(endedBy: .windowClose)
    await clock.fire()
  }

  @Test("an encoder that never returns, then returns late, changes nothing after the deadline")
  func encodeThatEndsLate() async throws {
    let clock = DeadlineClock()
    let encoder = BlockingEncoder()
    let returns = ReturnLog()
    let worker = SettingsSearchMeaningWorker { Self.loaded(encoder) }
    let model = await Self.meaningModel(worker, clock: clock, returns: returns)
    #expect(await Self.typeWithPassRunning(model, "alpha", clock: clock))
    #expect(await encoder.blocked.wait(), "the encoder never started")
    #expect(model.results.isEmpty && model.showsNoResults == false)
    let words = ["theme"]
    await clock.fire()
    #expect(await Self.waitUntil { model.meaningPass == .abandoned })
    #expect(model.results.map(\.entryID) == words)
    #expect(model.attempt?.meaningPending == false)
    // The encoder ignored the cancellation and answers now; the answer is dropped.
    encoder.release()
    #expect(await Self.waitUntil { returns.values == [false] }, "\(returns.values)")
    #expect(model.meaningPass == .abandoned)
    #expect(model.results.map(\.entryID) == words, "a late meaning answer replaced the results")
    #expect(model.meaningElapsedMilliseconds == nil)
    // The rest of this window session answers by words only; the next session uses meaning.
    model.setQuery("alpha theme")
    #expect(await Self.ready(model))
    #expect(model.meaningPass == .skipped, "retried in the same window session")
    model.reset(endedBy: .windowClose)
    model.setQuery("alpha")
    #expect(
      await Self.waitUntil {
        !model.isWordSearchPending && model.meaningModel == .ready && model.meaningPass == .completed
      }, "\(model.meaningPass)")
    await clock.fire()
  }

  @Test("a meaning load that fails leaves the word answer final at once")
  func failedLoadFallsBack() async throws {
    let clock = DeadlineClock()
    let worker = SettingsSearchMeaningWorker {
      throw SettingsSearchMeaningWorker.LoadFailure(reason: .loadFailed)
    }
    let model = await Self.meaningModel(worker, clock: clock)
    model.setQuery("alpha")
    #expect(await Self.ready(model))
    #expect(model.meaningPass == .skipped)
    #expect(model.results.map(\.entryID) == ["theme"])
    #expect(await Self.waitUntil { model.meaningModel == .notLoaded }, "the failed load never ended")
    await clock.fire()
  }

  @Test("a failed meaning load is retried in the next window session, and only then")
  func failedLoadRecoversAfterClose() async throws {
    let clock = DeadlineClock()
    let calls = LoadCounter()
    let worker = SettingsSearchMeaningWorker {
      await calls.count()
      if await calls.value == 1 { throw SettingsSearchMeaningWorker.LoadFailure(reason: .loadFailed) }
      return Self.loaded()
    }
    let model = await Self.meaningModel(worker, clock: clock)
    model.setQuery("alpha")
    #expect(await Self.ready(model))
    #expect(await Self.waitUntil { model.meaningModel == .notLoaded }, "the failed load never ended")
    model.setQuery("alpha theme")
    #expect(model.meaningPass == .skipped && model.meaningModel == .notLoaded,
            "retried inside the same window session")
    #expect(await calls.value == 1)
    model.reset(endedBy: .windowClose)
    model.setQuery("alpha")
    #expect(
      await Self.waitUntil {
        !model.isWordSearchPending && model.meaningModel == .ready && model.meaningPass == .completed
      }, "\(model.meaningPass)")
    #expect(await calls.value == 2)
    await clock.fire()
  }

  @Test("missing meaning assets stay off after the window closes")
  func missingAssetsStayOff() async throws {
    let clock = DeadlineClock()
    let calls = LoadCounter()
    let worker = SettingsSearchMeaningWorker {
      await calls.count()
      throw SettingsSearchMeaningWorker.LoadFailure(reason: .assetsMissing)
    }
    let model = await Self.meaningModel(worker, clock: clock)
    model.setQuery("alpha")
    #expect(await Self.ready(model))
    #expect(await Self.waitUntil { model.meaningModel == .notLoaded }, "the load never ended")
    model.reset(endedBy: .windowClose)
    model.setQuery("alpha")
    #expect(
      await Self.waitUntil {
        !model.isWordSearchPending && model.meaningPass == .skipped && model.meaningModel == .notLoaded
      }, "the second ask never ended")
    #expect(await worker.ensureLoaded() == .skipped(.assetsMissing))
    #expect(await calls.value == 1, "missing assets were loaded again")
    await clock.fire()
  }

  @Test("after an encoding failure, the next window reloads without holding the answer, then gets meaning")
  func reloadAfterEncodeFailureNeverWaits() async throws {
    let clock = DeadlineClock()
    let calls = LoadCounter()
    let secondLoad = AsyncGate()
    let reloading = Latch()
    let worker = SettingsSearchMeaningWorker {
      await calls.count()
      if await calls.value == 1 {
        return Self.loaded(
          SettingsSearchMeaningWorkerTests.ScriptedEncoder(log: .init(initialState: []), failing: ["beta"]), places: Self.catalogPlaces(aligned: ["theme", "showInDock"]))
      }
      await reloading.open()
      await secondLoad.wait()
      return Self.loaded()
    }
    let returns = ReturnLog()
    let releases = ReturnLog()
    let model = await Self.meaningModel(worker, clock: clock, returns: returns)
    model.meaningSourceReleaseReturned = { [unowned model] in releases.values.append($0 && model.query == "alpha theme" && model.meaningPass == .completed) }
    let holds = ReturnLog()
    let gate = AsyncGate()
    let replacementGate = AsyncGate()
    model.beforeMeaningCompletionForTesting = {
      holds.values.append(true)
      #expect(await (holds.values.count == 1 ? gate : replacementGate).waitBounded())
      if holds.values.count == 2 {
        #expect(await worker.placeVectors != nil, "the superseded pass, or this one before acceptance, released the rows")
      }
    }
    #expect(await Self.typeWithPassRunning(model, "alpha", clock: clock))
    #expect(await Self.waitUntil { holds.values.count == 1 }, "the first pass never built its view")
    model.setQuery("alpha theme")
    await gate.open()
    #expect(await Self.waitUntil { returns.values == [false] }, "\(returns.values)")
    await replacementGate.open()
    #expect(await Self.waitUntil { releases.values == [true] }, "\(releases.values)")
    #expect(await worker.placeVectors == nil, "the worker kept its rows after the handoff")
    model.setQuery("alpha")
    #expect(await Self.waitUntil { model.meaningPass == .completed && model.results.contains { $0.entryID == "showInDock" && $0.coverage == 0 } }, "\(model.results)")
    #expect(await calls.value == 1 && releases.values == [true], "\(releases.values)")
    model.setQuery("beta")
    #expect(await Self.waitUntil { model.meaningModel == .ready && model.meaningPass == .skipped },
            "the encoding failure did not end the pass: \(model.meaningPass)")
    // In the live app a window close tears down the view, so reopening creates a fresh model and worker; this same-model reload keeps its reloaded rows by design (#5171 recorded limit).
    model.reset(endedBy: .windowClose)
    let deadlines = await clock.registered
    model.setQuery("alpha")
    #expect(await reloading.wait(), "the next window did not load again")
    #expect(await Self.waitUntil { !model.isWordSearchPending && model.results.map(\.entryID) == ["theme"] })
    // Reloading: the word answer is final and no meaning pass is waiting on a deadline.
    #expect(model.meaningModel == .loading && model.meaningPass == .skipped)
    #expect(model.showsNoResults == false)
    #expect(await clock.registered == deadlines, "a pass waited on the reload")
    await secondLoad.open()
    #expect(
      await Self.waitUntil {
        !model.isWordSearchPending && model.meaningModel == .ready && model.meaningPass == .completed
      }, "\(model.meaningPass)")
    #expect(await calls.value == 2)
    await clock.fire()
  }

  @Test("a healthy close and reopen asks the loaded model again and loads nothing")
  func healthyReopenLoadsNothing() async throws {
    let clock = DeadlineClock()
    let calls = LoadCounter()
    let worker = SettingsSearchMeaningWorker {
      await calls.count()
      return Self.loaded()
    }
    let model = await Self.meaningModel(worker, clock: clock)
    model.setQuery("alpha")
    #expect(
      await Self.waitUntil {
        !model.isWordSearchPending && model.meaningPass == .completed && model.meaningModel == .ready
      })
    model.reset(endedBy: .windowClose)
    model.setQuery("alpha")
    #expect(
      await Self.waitUntil {
        !model.isWordSearchPending && model.meaningPass == .completed && model.meaningModel == .ready
      })
    #expect(await calls.value == 1)
    await clock.fire()
  }

  @Test("closing and reopening during a load shares that load, and the reopened window gets meaning")
  func closeDuringLoadSharesIt() async throws {
    let clock = DeadlineClock()
    let load = AsyncGate()
    let calls = LoadCounter()
    let started = Latch()
    let worker = SettingsSearchMeaningWorker {
      await calls.count()
      await started.open()
      await load.wait()
      return Self.loaded()
    }
    let model = await Self.meaningModel(worker, clock: clock)
    model.setQuery("alpha")
    #expect(await Self.ready(model))
    #expect(await started.wait(), "the load never started")
    model.reset(endedBy: .windowClose)
    model.setQuery("zzqx")
    #expect(
      await Self.waitUntil {
        !model.isWordSearchPending && model.meaningModel == .loading && model.meaningPass == .skipped
      })
    await load.open()
    #expect(await Self.waitUntil { model.meaningPass == .completed }, "\(model.meaningPass)")
    #expect(await calls.value == 1, "the reopened window started a second load")
    #expect(model.query == "zzqx")
    #expect(model.meaningElapsedMilliseconds != nil)
    await clock.fire()
  }

  // #4928: scoring and typo matching used to run synchronously on @MainActor inside setQuery,
  // blocking the main thread for 2 s+ (ENVIOUSWISPR-A6, -AK, -AG, -DN).
  @Test(
    "typing after the index is ready never runs scoring synchronously on the main actor (#4928)",
    .bug("https://github.com/saurabhav88/EnviousWispr/issues/4928", "off-main word scoring"))
  func typingNeverScoresSynchronouslyOnMain() async throws {
    let model = try Self.model()
    #expect(await Self.prepared(model))
    model.setQuery("dock")
    #expect(await Self.ready(model))
    let clock = ContinuousClock()
    let started = clock.now
    model.setQuery("micorphone")
    let syncElapsed = started.duration(to: clock.now)
    print("SettingsSearch setQuery sync elapsed (#4928 probe): \(syncElapsed)")
    #expect(
      model.results.isEmpty,
      "setQuery scored synchronously on @MainActor before returning")
    #expect(model.submit() == nil, "Return acted before async results arrived")
    #expect(await Self.waitUntil { model.results.first?.entryID == "inputDevice" })
  }

  @Test("a slow background search keeps main free, discards out-of-order results, and handles pending commands (#4928)")
  func slowWordSearchKeepsMainFreeAndDiscardsStale() async {
    let full = Self.fixture([(.theme, "slow"), (.showInDock, "fast")])
    let slowEntered = Latch()
    let slowGate = AsyncGate()
    let returns = ReturnLog()
    let finished = FinishedLog()
    let mainThreadCalls = OSAllocatedUnfairLock(initialState: [Bool]())
    let model = SettingsSearchModel(
      loadIndex: { full }, titleIndex: { full },
      wordSearch: { query, index, isCancelled in
        mainThreadCalls.withLock { $0.append(Thread.isMainThread) }
        if query == "slow" {
          await slowEntered.open()
          _ = await slowGate.waitBounded()
          // Ignore cancellation to force a real non-nil stale result back to @MainActor.
          return SettingsSearchModel.defaultWordSearch(
            query: query, index: index, isCancelled: { false })
        }
        return SettingsSearchModel.defaultWordSearch(
          query: query, index: index, isCancelled: isCancelled)
      },
      usageMetricsOn: { true }, emitFinished: { finished.rows.append($0) },
      announce: { _ in }, announcementDelay: .milliseconds(20))
    model.wordSearchReturned = { returns.values.append($0) }
    #expect(await Self.prepared(model))
    model.setQuery("seed")
    // Trigger full-index load and drain both setup word searches (title + full) before testing.
    #expect(await Self.ready(model))
    #expect(await Self.waitUntil { returns.values.count == 2 })
    model.reset()
    returns.values = []

    model.setQuery("slow")
    #expect(await slowEntered.wait())
    #expect(model.isWordSearchPending)
    #expect(model.showsNoResults == false)
    #expect(model.showsPanel == false)
    #expect(model.submit() == nil)
    // A newer query finishes immediately while "slow" is still blocked off-main.
    model.setQuery("fast")
    #expect(await Self.waitUntil { model.results.map(\.entryID) == ["showInDock"] })
    #expect(returns.values == [true])
    // Releasing the older search must not overwrite "fast".
    await slowGate.open()
    #expect(await Self.waitUntil { returns.values.count == 2 })
    #expect(returns.values == [true, false])
    #expect(model.results.map(\.entryID) == ["showInDock"])
    #expect(mainThreadCalls.withLock { !$0.isEmpty && $0.allSatisfy { !$0 } })

    // Pending search focus loss closes the waiting dropdown; pending Escape logs .abandoned.
    let focusGate = AsyncGate()
    let focusEntered = Latch()
    let pendingModel = SettingsSearchModel(
      loadIndex: { full }, titleIndex: { full },
      wordSearch: { query, index, isCancelled in
        if query == "zzqx" {
          await focusEntered.open()
          _ = await focusGate.waitBounded()
        }
        return SettingsSearchModel.defaultWordSearch(
          query: query, index: index, isCancelled: isCancelled)
      },
      usageMetricsOn: { true }, emitFinished: { finished.rows.append($0) },
      announce: { _ in }, announcementDelay: .milliseconds(20))
    pendingModel.setQuery("seed")
    #expect(await Self.ready(pendingModel))
    pendingModel.reset()
    pendingModel.setQuery("zzqx")
    #expect(await focusEntered.wait())
    pendingModel.searchFocusLeft()
    #expect(pendingModel.isPanelPresented == false)
    pendingModel.reopenPanel()
    pendingModel.reset(endedBy: .escape)
    #expect(finished.rows.last?.outcome == .abandoned)
    #expect(finished.rows.last?.query == nil)
    await focusGate.open()
  }

  @Test("lost host focus prevents a pending panel from revealing even before SwiftUI FocusState catches up (#4928)")
  func pendingRevealChecksLiveHostFocus() async {
    let full = Self.fixture([(.theme, "alpha")])
    let gate = AsyncGate()
    let entered = Latch()
    let clock = DeadlineClock()
    let returns = ReturnLog()
    let worker = SettingsSearchMeaningWorker {
      Self.loaded(places: Self.catalogPlaces(aligned: ["theme"]))
    }
    var allowPendingPanel = true
    let model = SettingsSearchModel(
      loadIndex: { full }, titleIndex: { full },
      wordSearch: { query, index, isCancelled in
        if query == "alpha" {
          await entered.open()
          _ = await gate.waitBounded()
        }
        return SettingsSearchModel.defaultWordSearch(
          query: query, index: index, isCancelled: isCancelled)
      },
      meaningWorker: worker, meaningDeadlineElapses: { await clock.wait() },
      announce: { _ in }, announcementDelay: .milliseconds(20))
    model.canPresentPendingPanel = { allowPendingPanel }
    model.wordSearchReturned = { returns.values.append($0) }
    #expect(await Self.prepared(model))
    model.setQuery("seed")
    #expect(await Self.ready(model))
    #expect(await Self.waitUntil { returns.values.count == 2 })
    model.reset()
    returns.values = []

    // Word result arrives after AppKit focus left, without calling searchFocusLeft().
    model.setQuery("alpha")
    #expect(await entered.wait())
    allowPendingPanel = false
    await gate.open()
    #expect(await Self.waitUntil { returns.values == [true] })
    #expect(await Self.waitUntil { model.meaningPass == .completed })
    #expect(model.isPanelPresented == false)
    #expect(model.showsPanel == false)
    #expect(model.results.map(\.entryID) == ["theme"])
    allowPendingPanel = true
    model.reopenPanel()
    #expect(model.showsPanel)

    // Zero-match "No settings match" reveal via meaning deadline also respects live host focus.
    let meaningEntered = Latch()
    let meaningGate = AsyncGate()
    model.beforeMeaningCompletionForTesting = {
      await meaningEntered.open()
      _ = await meaningGate.waitBounded()
    }
    let beforeDeadline = await clock.registered
    model.setQuery("zzqx")
    #expect(await Self.ready(model))
    #expect(await meaningEntered.wait())
    #expect(await clock.waitForRegistration(after: beforeDeadline))
    allowPendingPanel = false
    await clock.fire()
    #expect(await Self.waitUntil { model.meaningPass == .abandoned })
    #expect(model.isPanelPresented == false)
    #expect(model.showsPanel == false)
    model.beforeMeaningCompletionForTesting = nil
    await meaningGate.open()
  }

  @Test("meaning readiness reuses cached word hits without re-scoring (#4928)")
  func meaningReadinessReusesCachedWordHits() async throws {
    let full = Self.fixture([(.theme, "alpha")])
    let clock = DeadlineClock()
    let loadGate = AsyncGate()
    let started = Latch()
    let wordCalls = LoadCounter()
    let returns = ReturnLog()
    let worker = SettingsSearchMeaningWorker {
      await started.open()
      await loadGate.wait()
      return Self.loaded(places: Self.catalogPlaces(aligned: ["theme", "showInDock"]))
    }
    let model = SettingsSearchModel(
      loadIndex: { full }, titleIndex: { full },
      wordSearch: { query, index, isCancelled in
        await wordCalls.count()
        return SettingsSearchModel.defaultWordSearch(
          query: query, index: index, isCancelled: isCancelled)
      },
      meaningWorker: worker, meaningDeadlineElapses: { await clock.wait() },
      announce: { _ in }, announcementDelay: .milliseconds(20))
    model.wordSearchReturned = { returns.values.append($0) }
    #expect(await Self.prepared(model))
    model.setQuery("alpha")
    #expect(await Self.ready(model))
    #expect(await Self.waitUntil { returns.values.count == 2 })
    #expect(await started.wait())
    let baselineCalls = await wordCalls.value
    #expect(baselineCalls >= 1)
    await loadGate.open()
    #expect(await Self.waitUntil { model.meaningPass == .completed })
    #expect(model.results.contains { $0.entryID == "showInDock" && $0.coverage == 0 })
    #expect(await wordCalls.value == baselineCalls, "meaningLoadFinished re-ran word scoring")
    await clock.fire()
  }
}

/// Every return of meaning work, in order: true when the panel used it.
@MainActor @Observable final class ReturnLog { var values: [Bool] = [] }

/// Opens once; waits ignore cancellation unless explicitly enabled.
actor Latch {
  private typealias Completion = (Bool, Task<Void, Never>?)
  private struct Waiter {
    let continuation: CheckedContinuation<Completion, Never>
    let timeout: Task<Void, Never>
  }

  private var isOpen = false
  private var waiters: [Int: Waiter] = [:]
  private var nextID = 0

  func open() {
    isOpen = true
    for id in Array(waiters.keys) { settle(id, opened: true) }
  }

  func wait(
    seconds: Double = 5, cancellable: Bool = false
  ) async -> Bool {
    let id = nextID
    nextID += 1
    let completion: Completion = await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        guard cancellable == false || Task.isCancelled == false else {
          continuation.resume(returning: (false, nil))
          return
        }
        guard isOpen == false else {
          continuation.resume(returning: (true, nil))
          return
        }
        let timeout = Task {
          do {
            // deadline-fallback: bounds an absent signal.
            try await Task.sleep(for: .seconds(seconds))
          } catch {
            return
          }
          self.settle(id, opened: false)
        }
        waiters[id] = Waiter(
          continuation: continuation, timeout: timeout)
      }
    } onCancel: {
      if cancellable {
        Task { await self.settle(id, opened: false) }
      }
    }
    await completion.1?.value
    return completion.0
  }

  private func settle(_ id: Int, opened: Bool) {
    guard let waiter = waiters.removeValue(forKey: id) else { return }
    waiter.timeout.cancel()
    waiter.continuation.resume(returning: (opened, waiter.timeout))
  }
}

/// The meaning pass's deadline under the test's control: each pass's deadline waits here until
/// `fire()`, which passes every deadline waiting now and none that start later.
actor DeadlineClock {
  private var waiting: [Latch] = []
  private(set) var registered = 0
  private var registration = Latch()

  func wait(seconds: Double = 5, sourceLocation: SourceLocation = #_sourceLocation) async {
    let deadline = Latch()
    waiting.append(deadline)
    registered += 1
    let notice = registration
    registration = Latch()
    await notice.open()
    let fired = await deadline.wait(
      seconds: seconds, cancellable: true)
    waiting.removeAll { $0 === deadline }
    if fired == false && Task.isCancelled == false {
      Issue.record("DeadlineClock was not fired", sourceLocation: sourceLocation)
    }
  }

  func waitForRegistration(after count: Int) async -> Bool {
    if registered > count { return true }
    return await registration.wait()
  }

  func fire() async {
    let due = waiting
    waiting = []
    for deadline in due { await deadline.open() }
  }
}

/// An encoder that blocks its thread on every search (never on the self-test) until released,
/// and ignores cancellation, like a Core ML call.
struct BlockingEncoder: SettingsSearchQueryEncoding, Sendable {
  let blocked = Latch()
  private let gate = DispatchSemaphore(value: 0)

  func encode(_ text: String) throws -> [Float] {
    if text != "reference" {
      let blocked = blocked
      Task { await blocked.open() }
      gate.wait()
      gate.signal()
    }
    return [1, 0, 0]
  }

  func release() { gate.signal() }
}

/// A title-only build the test holds open (#4772). Off the main thread it waits, bounded, for
/// `release()`; on the main thread it returns at once, so code that builds on main fails the
/// test's assertions instead of deadlocking. `calls` records, per build, whether it ran on main.
final class HeldTitleBuild: Sendable {
  private let released = DispatchSemaphore(value: 0)
  private let mainThreadCalls = OSAllocatedUnfairLock(initialState: [Bool]())
  private let index: SettingsSearchIndex

  init(_ index: SettingsSearchIndex) { self.index = index }

  var builder: @Sendable () -> SettingsSearchIndex {
    { [self] in
      let onMain = Thread.isMainThread
      mainThreadCalls.withLock { $0.append(onMain) }
      if !onMain { _ = released.wait(timeout: .now() + 5) }
      return index
    }
  }

  func release() { released.signal() }
  var calls: [Bool] { mainThreadCalls.withLock { $0 } }
}

/// Resumes a continuation once, whichever of the change or the deadline comes first.
@MainActor final class ResumeOnce {
  private var continuation: CheckedContinuation<Void, Never>?
  init(_ continuation: CheckedContinuation<Void, Never>) { self.continuation = continuation }
  func resume() {
    continuation?.resume()
    continuation = nil
  }
}

/// A one-shot gate a test opens to let a parked load finish.
actor LoadCounter {
  private(set) var value = 0
  func count() { value += 1 }
}

actor AsyncGate {
  private let released = Latch()

  func wait(seconds: Double = 5, sourceLocation: SourceLocation = #_sourceLocation) async {
    if await waitBounded(seconds: seconds) == false {
      Issue.record("AsyncGate signal was not received", sourceLocation: sourceLocation)
    }
  }

  func waitBounded(seconds: Double = 5) async -> Bool {
    await released.wait(seconds: seconds)
  }

  func open() async { await released.open() }
}

@Suite(.tags(.harnessContract))
struct SettingsSearchSignalHarnessTests {
  @Test("a missing gate signal gives up; an opened gate answers true")
  func gateHasABound() async {
    let gate = AsyncGate()
    #expect(await gate.waitBounded(seconds: 0.001) == false)
    await gate.open()
    #expect(await gate.waitBounded(seconds: 0.001))
  }

  @Test("an unfired clock reports the missing manual signal")
  func missingClockIsAFailure() async {
    await withKnownIssue("The fixture must report its missing fire") {
      await DeadlineClock().wait(seconds: 0.001)
    } matching: { issue in
      issue.comments.contains { $0.rawValue == "DeadlineClock was not fired" }
    }
  }

  @Test("a fired clock completes without a missing-signal issue")
  func clockFireIsQuiet() async throws {
    let clock = DeadlineClock()
    let pending = Task { await clock.wait() }
    let registered = await clock.waitForRegistration(after: 0)
    await clock.fire()
    await pending.value
    try #require(registered)
  }

  @Test("cancellation completes without firing or expiring the clock")
  func cancelledClockIsQuiet() async throws {
    let clock = DeadlineClock()
    let finished = Latch()
    let pending = Task {
      await clock.wait(seconds: 60)
      await finished.open()
    }
    let registered = await clock.waitForRegistration(after: 0)
    pending.cancel()
    let completed = await finished.wait(seconds: 5)

    // Failure-only cleanup; never supplies a successful observation.
    if completed == false { await clock.fire() }
    await pending.value
    try #require(registered)
    #expect(completed, "cancellation needed a fire or deadline expiry")
  }

  @Test("cancellation before registration leaves the latch closed")
  func alreadyCancelledLatchIsQuiet() async {
    let latch = Latch()
    let finished = Latch()
    let pending = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      let result = await latch.wait(seconds: 60, cancellable: true)
      await finished.open()
      return result
    }
    let completed = await finished.wait(seconds: 5)
    if completed == false { await latch.open() }
    let result = await pending.value
    #expect(completed)
    #expect(result == false)
    await latch.open()
    #expect(await latch.wait())
  }
}
