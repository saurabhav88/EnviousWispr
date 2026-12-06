import Foundation
import Speech
import Testing
import os

@testable import EnviousWisprLivePreview

/// #2080 — the Apple language-pack catalogue.
///
/// These exist because of the injection seam: Apple's inventory API is entirely static, so
/// without `Dependencies` there would be no way to drive `install(tag:)` from a test at all.
struct ApplePackCatalogTests {

  /// Records every call the catalogue makes, in order, so a test can assert the SEQUENCE rather
  /// than just the outcome. The reserve/install/release order is the contract.
  private actor Journal {
    private(set) var calls: [String] = []
    func note(_ call: String) { calls.append(call) }
  }

  /// A real `LocaleClaims` over a fake inventory, journalling every claim and release.
  ///
  /// The catalogue no longer carries its own reserve/release seams — #2145 found the recognizer's
  /// copy and this one making different decisions about a claim neither owned — so these tests now
  /// drive the SAME transaction production uses instead of a stand-in for it.
  private func makeClaims(
    journal: Journal, reserved: [String] = [], refuses: Bool = false,
    kept: [String: KeptDisposition] = [:], reserveError: (any Error)? = nil,
    copies: AppCopies = .alone
  ) -> LocaleClaims {
    let box = ReservedBox(reserved)
    return LocaleClaims(
      keptStore: .ephemeral(kept),
      inventory: LocaleInventory(
        reserved: { await box.locales() },
        reserve: { locale in
          await journal.note("reserve:\(locale.identifier(.bcp47))")
          if let reserveError { throw reserveError }
          return refuses ? false : await box.add(locale.identifier(.bcp47))
        },
        release: { locale in
          await journal.note("release:\(locale.identifier(.bcp47))")
          return await box.remove(locale.identifier(.bcp47))
        },
        maximumReserved: { 5 }
      ), copies: copies)
  }

  /// #5140: every report the catalogue sends, as one comparable line each.
  private final class Reports: Sendable {
    private let lines = OSAllocatedUnfairLock<[String]>(initialState: [])
    var all: [String] { lines.withLock { $0 } }
    var sink: @Sendable (PackReport) -> Void {
      { report in self.lines.withLock { $0.append(Self.line(report)) } }
    }
    private static func line(_ report: PackReport) -> String {
      guard case let .installEnded(tag, outcome, count, limit, error) = report else {
        guard case let .keptMissing(tags, count, limit) = report else { return "" }
        return "missing \(tags) \(count)/\(limit)"
      }
      let counts = "\(count.map(String.init) ?? "-")/\(limit.map(String.init) ?? "-")"
      return "\(outcome.rawValue) \(tag) \(counts)" + (error.map { " " + id($0) } ?? "")
    }
    static func id(_ error: any Error) -> String { "\((error as NSError).domain)#\((error as NSError).code)" }
  }

  private actor InstalledBox {
    private var tags: [String]
    init(_ tags: [String]) { self.tags = tags }
    var current: [String] { tags }
    func add(_ tag: String) { tags.append(tag) }
  }

  private actor ReservedBox {
    private var tags: [String]
    init(_ tags: [String]) { self.tags = tags }
    func locales() -> [Locale] { tags.map { Locale(identifier: $0) } }
    func add(_ tag: String) -> Bool {
      if tags.contains(tag) { return false }
      tags.append(tag)
      return true
    }
    func remove(_ tag: String) -> Bool {
      guard let i = tags.firstIndex(of: tag) else { return false }
      tags.remove(at: i)
      return true
    }
    var current: [String] { tags }
  }

  private func makeDeps(
    journal: Journal,
    supported: [String] = ["en-US", "fr-FR", "de-DE"],
    installed: [String] = ["en-US"],
    installFails: Bool = false,
    installLands: Bool = true,
    cancelsWhileFailing: Bool = false
  ) -> ApplePackCatalog.Dependencies {
    // A successful install LISTS the language afterwards, as Apple's does (#5123: the keep commits
    // only for a language this module actually lists).
    let box = InstalledBox(installed)
    return .init(
      supportedTags: {
        await journal.note("supported")
        return supported
      },
      installedTags: {
        await journal.note("installed")
        return await box.current
      },
      install: { tag in
        await journal.note("install:\(tag)")
        if cancelsWhileFailing { withUnsafeCurrentTask { $0?.cancel() } }
        if installFails { throw LivePreviewError.notPrepared }
        if installLands { await box.add(tag) }
      }
    )
  }

  @Test("The snapshot marks exactly the installed languages, and enumerates without reserving")
  func snapshotMarksInstalledAndNeverReserves() async {
    let journal = Journal()
    let catalog = ApplePackCatalog(
      dependencies: makeDeps(journal: journal), claims: makeClaims(journal: journal))

    let packs = await catalog.snapshot()

    #expect(packs.count == 3)
    #expect(packs.first { $0.tag == "en-US" }?.isInstalled == true)
    #expect(packs.first { $0.tag == "fr-FR" }?.isInstalled == false)

    // The measured reason this matters: `status(forModules:)` reads `.supported` until a locale
    // is RESERVED, so an implementation that reserved in order to answer would burn the
    // five-slot budget just to draw a list.
    let calls = await journal.calls
    #expect(
      !calls.contains { $0.hasPrefix("reserve:") },
      "enumeration must not reserve anything, got: \(calls)")
  }

  /// #5123: macOS deletes a downloaded language within seconds of the last claim going (measured,
  /// bundled app, macOS 27.3). This test's predecessor asserted the release ("reserves, installs,
  /// then releases") and passed on the parent commit; that release is the bug.
  @Test("Installing reserves, installs, and keeps the claim")
  func installReservesInstallsKeeps() async throws {
    let journal = Journal()
    let reports = Reports()
    let catalog = ApplePackCatalog(
      dependencies: makeDeps(journal: journal), claims: makeClaims(journal: journal),
      report: reports.sink)

    let result = try await catalog.install(tag: "fr-FR")
    #expect(reports.all == ["kept fr-FR 1/4"])

    let calls = await journal.calls
    let reserve = calls.firstIndex(of: "reserve:fr-FR")
    let install = calls.firstIndex(of: "install:fr-FR")
    #expect(reserve != nil && install != nil, "got: \(calls)")
    #expect(reserve! < install!, "must reserve before installing")
    #expect(!calls.contains("release:fr-FR"), "releasing lets macOS delete the language: \(calls)")
    #expect(result.outcome == .kept)
    #expect(result.packs.first { $0.tag == "fr-FR" }?.keptStatus == .secured)
  }

  /// The reservation is a scarce slot (five per process). Leaking one on the failure path would
  /// silently shrink the budget every time a download failed.
  /// #5140: also when the task was cancelled during the failing transfer, since an installer error
  /// outranks a cancel in what the press throws and reports.
  @Test("A failed install still releases its reservation", arguments: [false, true])
  func failedInstallStillReleases(cancelled: Bool) async {
    let journal = Journal()
    let reports = Reports()
    let catalog = ApplePackCatalog(
      dependencies: makeDeps(journal: journal, installFails: true, cancelsWhileFailing: cancelled),
      claims: makeClaims(journal: journal), report: reports.sink)

    await #expect(throws: LivePreviewError.notPrepared) {
      _ = try await Task { try await catalog.install(tag: "fr-FR") }.value
    }
    #expect(reports.all == ["failed fr-FR 0/4 \(Reports.id(LivePreviewError.notPrepared))"])

    let calls = await journal.calls
    #expect(calls.contains("release:fr-FR"), "reservation leaked on the failure path: \(calls)")
  }

  /// Review found this: the catalogue carried a SECOND, weaker copy of the reservation logic that
  /// omitted the eviction step the recognizer already had, so after previewing five languages the
  /// sixth Download refused and the button stopped working for exactly the multilingual user this
  /// page exists for.
  ///
  /// #2145 removed the copy rather than aligning it: both halves now go through `LocaleClaims`.
  /// The property this test protects is unchanged — a full table must not make installation
  /// impossible — but it is now asserted against the real transaction. #5167: the table is full of
  /// leftovers nobody kept (#5167's "2 of 4" refusal), and the download's sweep gives them back.
  @Test("Installing still works when the claim table is full of leftovers")
  func installSucceedsWhenReservationsAreFull() async throws {
    let journal = Journal()
    let claims = makeClaims(journal: journal, reserved: ["a-AA", "b-BB", "c-CC", "d-DD", "e-EE"])
    let installed = InstalledBox(["en-US"])
    let catalog = ApplePackCatalog(
      dependencies: .init(
        supportedTags: { ["en-US", "fr-FR", "it-IT"] },
        installedTags: { await installed.current },
        install: { tag in await installed.add(tag) }
      ),
      claims: claims)

    let packs = try await catalog.install(tag: "it-IT").packs

    #expect(
      packs.first { $0.tag == "it-IT" }?.isInstalled == true,
      "a full table of leftovers must not make installation impossible")
  }

  /// The sweep rule is worth nothing unless the running download protects its claim, and that wiring
  /// is the half a unit test of the rule cannot see (#5167: a preview ending mid-transfer queues a
  /// sweep).
  @Test("Installing holds its claim for the whole transfer, then keeps it")
  func installRegistersItsClaimWhileDownloading() async throws {
    let tag = "qq-QQ"  // must survive BCP-47 normalisation: "qq-CATALOGTEST" collapses to "qq"
    let duringInstall = Gate()
    let releaseInstall = Gate()
    let observed = ObservedCount()
    let journal = Journal()
    let claims = makeClaims(journal: journal)

    let catalog = ApplePackCatalog(
      dependencies: .init(
        supportedTags: { [tag] },
        installedTags: { [tag] },
        install: { _ in
          // Mid-transfer: exactly when a preview's end could queue a sweep.
          await claims.sweepNow()
          await observed.record(await journal.calls.contains("release:\(tag)") ? 0 : 1)
          await duringInstall.open()
          await releaseInstall.wait()
        }
      ),
      claims: claims)

    let install = Task { try await catalog.install(tag: tag) }
    #expect(await duringInstall.wait(), "the fake installer never ran")
    await releaseInstall.open()
    // Bounded: a lock held across the transfer would block the fake's sweep forever.
    _ = try await BoundedWait.result(of: install, onExpiry: { Task { await releaseInstall.open() } }).get()

    #expect(
      await observed.value == 1,
      "the claim must be protected DURING the transfer, or a sweep can take it mid-download")
    #expect(
      await journal.calls.contains("release:\(tag)") == false,
      "#5123: the kept claim is what stops macOS deleting the language")
  }

  /// The other half, and the one that breaks a user: a preview can be transcribing the same
  /// language this install fetched, which is reachable whenever the row the user pressed was stale.
  /// Releasing the claim when the download fails then lets macOS delete the language out from under
  /// an analyzer that is still reading it. #5167: the preview's lease defers the release to its end.
  @Test("A failed install does not release a claim a preview is still using")
  func installLeavesAReservationOthersStillNeed() async throws {
    let tag = "zz-ZZ"  // ditto; a tag whose bcp47 form differs would key the registry elsewhere
    let journal = Journal()
    let claims = makeClaims(journal: journal)
    let lease = try #require(await claims.beginUse(Locale(identifier: tag)))

    let catalog = ApplePackCatalog(
      dependencies: .init(
        supportedTags: { [tag] },
        installedTags: { [tag] },
        install: { _ in throw NSError(domain: "test", code: 1) }
      ),
      claims: claims)

    await #expect(throws: (any Error).self) { try await catalog.install(tag: tag) }

    #expect(
      await journal.calls.contains("release:\(tag)") == false,
      "releasing here lets macOS delete the language the preview is still reading")
    await claims.endUse(lease)
    await claims.waitForQueuedSweeps()
    #expect(await journal.calls.contains("release:\(tag)"), "the preview's end gives it back")
  }

  /// Round 8 of #2080 found the release sitting OUTSIDE the transaction lock, so a recording
  /// starting between the count check and the release could have its claim dropped. That was a
  /// property of the catalogue's own copy of the release path, and #2145 deleted that copy: there
  /// is now one implementation, `LocaleClaims`' sweep, which runs under the transaction lock and
  /// marks a tag as releasing in the same actor turn as its protection check (#5167).
  @Test("The catalogue owns no claim policy of its own")
  func catalogueCarriesNoClaimPolicy() throws {
    let url = RepoRoot.url.appending(
      path: "Sources/EnviousWisprLivePreview/Engines/ApplePackCatalog.swift")
    let source = LivePreviewNoAutoDownloadTests.codeOnly(
      try String(contentsOf: url, encoding: .utf8))

    #expect(
      source.contains("claims.beginKeepDownload("),
      "control: the catalogue does still take a claim, through the keep download")
    #expect(
      source.contains("AssetInventory.release") == false,
      "a second release path is how the two owners drifted apart in the first place")
    #expect(
      source.contains("reservedLocales") == false,
      "capacity and eviction belong to LocaleClaims, not here")
  }


  private actor ObservedCount {
    private(set) var value = -1
    func record(_ count: Int) { value = count }
  }

  @Test("A language kept from the other module still reaches the kept list for Remove")
  func keptPacksIncludeOtherModuleKeeps() async throws {
    let journal = Journal()
    let claims = makeClaims(journal: journal)
    // Kept through the meeting catalogue, which supports a language dictation does not list.
    let meeting = ApplePackCatalog(
      dependencies: makeDeps(journal: journal, supported: ["yue-CN"], installed: []), claims: claims)
    #expect(try await meeting.install(tag: "yue-CN").outcome == .kept)
    let dictation = ApplePackCatalog(
      dependencies: .init(
        supportedTags: { ["en-US"] }, installedTags: { ["en-US"] }, install: { _ in },
        anyModuleInstalledTags: { ["en-US", "yue-CN"] }),
      claims: claims)

    #expect(await dictation.snapshot().map(\.tag) == ["en-US"], "the available list is unchanged")
    let kept = await dictation.state().kept
    #expect(kept.map(\.tag) == ["yue-CN"])
    #expect(kept.first?.keptStatus == .secured)
    #expect(kept.first?.isInstalled == false, "not installed for dictation")
  }

  /// Cancellation that lands during the final reads must not report success.
  @Test("A download cancelled after the installer returned reports cancellation and keeps nothing")
  func lateCancellationIsReported() async throws {
    let journal = Journal()
    let claims = makeClaims(journal: journal)
    let reports = Reports()
    let handle = OSAllocatedUnfairLock<Task<PackInstallResult, any Error>?>(initialState: nil)
    let landed = OSAllocatedUnfairLock(initialState: false)
    let (start, go) = AsyncStream<Void>.makeStream()
    let catalog = ApplePackCatalog(
      dependencies: .init(
        supportedTags: { ["fr-FR"] },
        installedTags: {
          // The read right after the installer returns is where the cancel lands.
          if landed.withLock({ $0 }) { handle.withLock { $0 }?.cancel() }
          return landed.withLock { $0 } ? ["fr-FR"] : []
        },
        install: { _ in landed.withLock { $0 = true } }),
      claims: claims, report: reports.sink)
    let task = Task {
      for await _ in start { break }
      return try await catalog.install(tag: "fr-FR")
    }
    handle.withLock { $0 = task }
    go.yield()
    go.finish()

    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(reports.all == ["cancelled fr-FR 0/4"])
    #expect(await journal.calls.contains("release:fr-FR"), "not kept, so the new claim goes back")
    handle.withLock { $0 = nil }
    #expect(try await catalog.install(tag: "fr-FR").outcome == .kept, "and the next press is admitted")
  }

  @Test("A download cancelled before the transfer starts reports cancellation, not 'try again later'")
  func cancelBeforeTransferIsACancel() async throws {
    let journal = Journal()
    let box = ReservedBox([])
    let claims = LocaleClaims(
      keptStore: .ephemeral(),
      inventory: LocaleInventory(
        reserved: { await box.locales() },
        reserve: { locale in
          // The cancel lands as the reserve returns, so the transfer check is what declines.
          withUnsafeCurrentTask { $0?.cancel() }
          return await box.add(locale.identifier(.bcp47))
        },
        release: { await box.remove($0.identifier(.bcp47)) },
        maximumReserved: { 5 }),
      copies: .alone)
    let reports = Reports()
    let catalog = ApplePackCatalog(
      dependencies: makeDeps(journal: journal, installed: []), claims: claims, report: reports.sink)

    // The install runs in its own task so the cancel hits the download, never the test itself
    // (a cancelled test task is reported as skipped, which would hide a failure).
    let download = Task { try await catalog.install(tag: "fr-FR") }
    await #expect(throws: CancellationError.self) { try await download.value }
    #expect(reports.all == ["cancelled fr-FR 0/4"])
    #expect(await !journal.calls.contains("install:fr-FR"), "the transfer never started")
  }

  @Test("A cancel that lands after the keep was saved still reports the kept language")
  func cancelAfterKeepReportsKept() async throws {
    let journal = Journal()
    let claims = makeClaims(journal: journal)
    let reports = Reports()
    let reads = OSAllocatedUnfairLock(initialState: 0)
    let landed = OSAllocatedUnfairLock(initialState: false)
    let catalog = ApplePackCatalog(
      dependencies: .init(
        supportedTags: { ["fr-FR"] },
        installedTags: {
          // Read 1 decides the outcome; read 2 is the fresh state AFTER the keep was saved.
          let n = reads.withLock { $0 += 1; return $0 }
          if landed.withLock({ $0 }), n == 2 { withUnsafeCurrentTask { $0?.cancel() } }
          return landed.withLock { $0 } ? ["fr-FR"] : []
        },
        install: { _ in
          reads.withLock { $0 = 0 }
          landed.withLock { $0 = true }
        }),
      claims: claims, report: reports.sink)

    // Own task: the cancel must hit the download, not the test (a cancelled test is a skip).
    let download = Task { try await catalog.install(tag: "fr-FR") }
    let result = try await download.value
    #expect(download.isCancelled, "the cancel really landed on the download")
    #expect(result.outcome == .kept)
    #expect(reports.all == ["kept fr-FR 1/4"])
    #expect(await claims.keptStatus(installed: ["fr-FR"]) == ["fr-FR": .secured])
  }

  @Test("A download another copy pushed past the limit reports the limit notice, not a failure")
  func commitPastTheLimitReportsTheLimit() async throws {
    let box = ReservedBox(["de-DE", "es-ES", "it-IT"])
    let store = KeptLocaleStore.ephemeral(["de-DE": .kept, "es-ES": .kept, "it-IT": .kept])
    let claims = LocaleClaims(
      keptStore: store,
      inventory: LocaleInventory(
        reserved: { await box.locales() },
        reserve: { await box.add($0.identifier(.bcp47)) },
        release: { await box.remove($0.identifier(.bcp47)) },
        maximumReserved: { 5 }),
      copies: .alone)
    let landed = OSAllocatedUnfairLock(initialState: false)
    let reports = Reports()
    let catalog = ApplePackCatalog(
      dependencies: .init(
        supportedTags: { ["fr-FR"] },
        installedTags: { landed.withLock { $0 } ? ["fr-FR"] : [] },
        install: { _ in
          // During the transfer another copy keeps Dutch, then exits.
          store.save(store.load().merging(["nl-NL": .kept]) { $1 })
          _ = await box.add("nl-NL")
          landed.withLock { $0 = true }
        }),
      claims: claims, report: reports.sink)

    await #expect(throws: ApplePackCatalogError.keepLimitReached) {
      try await catalog.install(tag: "fr-FR")
    }
    #expect(reports.all == ["refused_limit fr-FR 4/4"])
    #expect(store.load()["fr-FR"] == nil)
    #expect(await !box.current.contains("fr-FR"), "French's claim went back")
  }

  /// Bounded latch, same shape as the model suite's: an unbounded wait would hang the run on the
  /// exact regression this test exists to catch.
  private actor Gate {
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
    private var isOpen = false

    func open() {
      isOpen = true
      let pending = waiters
      waiters = []
      pending.forEach { $0.continuation.resume(returning: true) }
    }

    @discardableResult
    func wait(timeout: Duration = .seconds(5)) async -> Bool {
      if isOpen { return true }
      let id = UUID()
      return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        waiters.append((id, continuation))
        Task { [weak self] in
          // settle: fail-fast deadline around the signal wait, never asserted on
          try? await Task.sleep(for: timeout)
          await self?.expire(id)
        }
      }
    }

    private func expire(_ id: UUID) {
      guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
      waiters.remove(at: index).continuation.resume(returning: false)
    }
  }

  /// Returning a fresh snapshot rather than reporting success is what keeps the UI honest when
  /// macOS disagrees with us — including the purge case, where a pack vanishes on its own.
  @Test("Installing returns freshly read state, not an assumed success")
  func installReturnsFreshState() async throws {
    let journal = Journal()
    let catalog = ApplePackCatalog(
      dependencies: makeDeps(journal: journal, installed: ["en-US", "fr-FR"]),
      claims: makeClaims(journal: journal))

    let packs = try await catalog.install(tag: "fr-FR").packs

    #expect(packs.first { $0.tag == "fr-FR" }?.isInstalled == true)
    let calls = await journal.calls
    #expect(
      calls.filter { $0 == "installed" }.count >= 1,
      "must re-read installed state after installing, got: \(calls)")
  }

  @Test("An install without a claim that leaves the pack missing fails (#4937)")
  func unclaimedInstallNeedsThePack() async throws {
    let journal = Journal()
    let reports = Reports()
    let catalog = ApplePackCatalog(
      dependencies: makeDeps(journal: journal, installLands: false),
      claims: makeClaims(journal: journal, refuses: true), report: reports.sink)
    await #expect(throws: ApplePackCatalogError.notInstalled) {
      try await catalog.install(tag: "fr-FR")
    }
    #expect(reports.all == ["not_installed fr-FR 0/4"])
    let acts = await journal.calls.filter { $0.hasPrefix("install:") || $0.hasPrefix("release:") }
    #expect(acts == ["install:fr-FR"])
  }

  /// #4105: each catalogue kind lists and installs its own module's assets. Read-only against the
  /// real system (enumeration takes no claim, per this type's doc), so it runs on macOS 26 hosts.
  @Test(
    "The meeting catalogue reads the meeting module's languages, not dictation's",
    .enabled(if: ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 26),
    .tags(.realBoundary), .realBoundaryRun)
  func catalogueKindsReadTheirOwnModule() async {
    guard #available(macOS 26.0, *) else { return }
    let tags: ([Locale]) -> [String] = { $0.map { $0.identifier(.bcp47) } }
    let meeting = ApplePackCatalog.Dependencies.live(.meeting)
    let dictation = ApplePackCatalog.Dependencies.live(.dictation)
    // The expected lists come from the Speech SDK itself, never through the factory under test, so
    // a factory branch wired to the other module fails here (second-pass review #4105).
    let meetingAvailable = SpeechTranscriber.isAvailable

    // Display order is independent of SDK order. Supported tags still produce one row each,
    // while installed tags are used only for membership.
    let meetingSupported = await meeting.supportedTags()
    let sdkMeetingSupported = meetingAvailable ? tags(await SpeechTranscriber.supportedLocales) : []
    #expect(
      meetingSupported.sorted() == sdkMeetingSupported.sorted(),
      "Meeting supported tags: actual \(meetingSupported), expected \(sdkMeetingSupported)")

    let meetingInstalled = await meeting.installedTags()
    let sdkMeetingInstalled = meetingAvailable ? tags(await SpeechTranscriber.installedLocales) : []
    #expect(
      Set(meetingInstalled) == Set(sdkMeetingInstalled),
      "Meeting installed tags: actual \(meetingInstalled), expected \(sdkMeetingInstalled)")

    let dictationSupported = await dictation.supportedTags()
    let sdkDictationSupported = tags(await DictationTranscriber.supportedLocales)
    #expect(
      dictationSupported.sorted() == sdkDictationSupported.sorted(),
      "Dictation supported tags: actual \(dictationSupported), expected \(sdkDictationSupported)")

    let dictationInstalled = await dictation.installedTags()
    let sdkDictationInstalled = tags(await DictationTranscriber.installedLocales)
    #expect(
      Set(dictationInstalled) == Set(sdkDictationInstalled),
      "Dictation installed tags: actual \(dictationInstalled), expected \(sdkDictationInstalled)")
  }


  /// #4105 (plan R1.2): a cancelled download keeps its claim until Apple's install call actually
  /// returns, then gives it back; cancelling the waiting task alone frees nothing early.
  @Test("A cancelled install holds the language until the install call returns")
  func cancelledInstallHoldsClaimUntilReturn() async throws {
    let journal = Journal()
    let claims = makeClaims(journal: journal)
    let reports = Reports()
    let entered = BoundedWait.Signal()
    let release = BoundedWait.Signal()
    let catalog = ApplePackCatalog(
      dependencies: .init(
        supportedTags: { ["de-DE"] }, installedTags: { [] },
        install: { _ in
          entered.fire()
          // The installer ignores cancellation until it returns, as Apple's transfer does.
          try? await BoundedWait.until(release)
          try Task.checkCancellation()
        }),
      claims: claims, report: reports.sink)

    let task = Task { try await catalog.install(tag: "de-DE") }
    do {
      try await BoundedWait.until(entered)
    } catch {
      release.fire()
      _ = await task.result
      throw error
    }
    await #expect(throws: ApplePackCatalogError.downloadInProgress) {
      try await catalog.install(tag: "fr-FR")
    }
    #expect(reports.all == ["refused_busy fr-FR -/-"])
    task.cancel()
    await claims.sweepNow()
    #expect(
      await journal.calls.contains("release:de-DE") == false, "still installing: the claim stays")

    release.fire()
    let outcome = try await BoundedWait.result(of: task, onExpiry: { release.fire() })
    #expect(throws: CancellationError.self) { try outcome.get() }
    #expect(Array(reports.all.dropFirst()) == ["cancelled de-DE 0/4"])
    #expect(await journal.calls.contains("release:de-DE"))
    // #5123: the app-wide download slot was freed, so the next press is admitted.
    await #expect(throws: ApplePackCatalogError.notInstalled) {
      try await catalog.install(tag: "de-DE")
    }
  }

  /// #5140: one report per press on the exits no other test reaches, each with its unchanged throw.
  @Test("Admission refusals and an unsecured install each report once")
  func remainingExitsReportOnce() async throws {
    let (journal, reports) = (Journal(), Reports())
    func catalog(_ claims: LocaleClaims) -> ApplePackCatalog {
      .init(
        dependencies: .init(supportedTags: { [] }, installedTags: { ["fr-FR"] }, install: { _ in }),
        claims: claims, report: reports.sink)
    }
    let full = makeClaims(journal: journal, kept: ["a": .kept, "b": .kept, "c": .kept, "d": .kept])
    await #expect(throws: ApplePackCatalogError.keepLimitReached) {
      try await catalog(full).install(tag: "fr-FR")
    }
    let slot = NSError(domain: "SFSpeechErrorDomain", code: 11)
    await #expect(throws: ApplePackCatalogError.noFreeSlot) {
      try await catalog(makeClaims(journal: journal, reserveError: slot)).install(tag: "fr-FR")
    }
    let other = NSError(domain: "SFSpeechErrorDomain", code: 7)
    await #expect(throws: other) {
      try await catalog(makeClaims(journal: journal, reserveError: other)).install(tag: "fr-FR")
    }
    let cancelled = Task {
      withUnsafeCurrentTask { $0?.cancel() }
      return try await catalog(makeClaims(journal: journal)).install(tag: "fr-FR")
    }
    await #expect(throws: CancellationError.self) { try await cancelled.value }
    let result = try await catalog(makeClaims(journal: journal, refuses: true)).install(tag: "fr-FR")
    #expect(result.outcome == .installedUnsecured)
    // #5167: another copy of the app running is the existing "try again later", before any reserve.
    let overlap = AppCopies(otherCopyRunning: { true }, observeExits: { _ in })
    let before = await journal.calls.count
    await #expect(throws: ApplePackCatalogError.noFreeSlot) {
      try await catalog(makeClaims(journal: journal, copies: overlap)).install(tag: "fr-FR")
    }
    #expect(await journal.calls.count == before, "refused before any Apple call")
    // #5167: Apple's installation request can reserve on its own; its code 11 is the same refusal.
    let requestFull = ApplePackCatalog(
      dependencies: .init(
        supportedTags: { [] }, installedTags: { [] }, install: { _ in throw slot }),
      claims: makeClaims(journal: journal), report: reports.sink)
    await #expect(throws: ApplePackCatalogError.noFreeSlot) {
      try await requestFull.install(tag: "fr-FR")
    }
    #expect(
      reports.all == [
        "refused_limit fr-FR -/-", "refused_no_slot fr-FR -/-",
        "claim_failed fr-FR -/- \(Reports.id(other))", "cancelled fr-FR -/-", "installed_unsecured fr-FR 0/4",
        "refused_no_slot fr-FR -/-", "refused_no_slot fr-FR 0/4",
      ])
  }

  /// #5140: only an opted-in read reports, only kept languages both modules lack, and nothing at
  /// all when the kept record changed during the read.
  @Test("A fresh sheet read reports kept languages macOS deleted, unless the kept record moved")
  func missingKeptLanguagesReport() async {
    let (journal, reports) = (Journal(), Reports())
    let claims = makeClaims(journal: journal, kept: ["fr-FR": .kept, "yue-CN": .kept])
    let mutate = OSAllocatedUnfairLock(initialState: 0)
    let catalog = ApplePackCatalog(
      dependencies: .init(
        supportedTags: { ["en-US", "fr-FR"] },
        installedTags: {
          let fr = Locale(identifier: "fr-FR")
          switch mutate.withLock({ $0 }) {
          case 1: _ = await claims.remove(Locale(identifier: "yue-CN"))
          case 2:  // the meeting card re-downloads the missing language during the read
            if let attempt = try? await claims.beginKeepDownload(fr) {
              _ = await claims.endKeepDownload(attempt, outcome: .installed)
            }
          default: break
          }
          return ["en-US"]
        },
        install: { _ in }, anyModuleInstalledTags: { ["en-US", "yue-CN"] }),
      claims: claims, report: reports.sink)

    _ = await catalog.state()
    #expect(reports.all.isEmpty, "a default read stays silent")
    _ = await catalog.state(reportMissing: true)
    #expect(reports.all == ["missing [\"fr-FR\"] 2/4"])
    for step in [1, 2] {
      mutate.withLock { $0 = step }
      _ = await catalog.state(reportMissing: true)
    }
    #expect(reports.all == ["missing [\"fr-FR\"] 2/4"], "a Remove or a re-download during the read drops it")
  }
}

/// #2080 — the consent guarantee, asserted where it can actually be proven.
///
/// **This is the authoritative proof, not the runtime snapshots.** Comparing `installedLocales`
/// before and after launch shows that no install COMPLETED; it cannot show that none BEGAN, and
/// the founder's directive is about starting. A source-level assertion that the recording path
/// contains no install call is the claim stated directly.
struct LivePreviewNoAutoDownloadTests {

  /// Strip `//` and `///` comments so the scan sees CODE only.
  ///
  /// Without this the guard matches its own documentation: the comment explaining that
  /// `prepare()` no longer calls `downloadAndInstall()` contains that very token, so a plain
  /// substring search reports the method as an installer. A matcher that cannot tell an ACTION
  /// from PROSE about one is the precision failure this codebase has hit repeatedly.
  static func codeOnly(_ source: String) -> String {
    source
      .split(separator: "\n", omittingEmptySubsequences: false)
      .map { line -> Substring in
        guard let idx = line.range(of: "//")?.lowerBound else { return line }
        return line[line.startIndex..<idx]
      }
      .joined(separator: "\n")
  }

  @Test("prepare() contains no install call, so recording can never start a download")
  func prepareDoesNotInstall() throws {
    let url = RepoRoot.url.appending(
      path: "Sources/EnviousWisprLivePreview/Engines/ApplePreviewRecognizer.swift")
    let source = Self.codeOnly(try String(contentsOf: url, encoding: .utf8))

    // **Both halves of preparation.** `prepare()` was split into a wrapper plus `performPrepare()`
    // when warm-up gained its claim protection, and this guard kept extracting only the wrapper —
    // so the warm-up code it exists to police silently fell outside it. The founder's directive is
    // that pressing record never downloads; a guard covering a ten-line wrapper does not enforce
    // that. Extract EVERY method the record path runs through, and fail if one is missing rather
    // than checking whatever remains.
    let preparationMethods = ["func prepare() async throws {", "func performPrepare() async throws {"]
    var bodies: [String: String] = [:]
    for signature in preparationMethods {
      guard let start = source.range(of: signature) else {
        Issue.record("\(signature) not found; preparation was renamed or restructured")
        return
      }
      let rest = source[start.upperBound...]
      let end = rest.range(of: "\n  }\n")?.lowerBound ?? rest.endIndex
      bodies[signature] = String(rest[..<end])
    }

    for (signature, body) in bodies {
      #expect(
        !body.contains("downloadAndInstall"),
        "\(signature) must never download: a record-key press is not consent for ~140 MB")
      #expect(
        !body.contains("assetInstallationRequest"),
        "\(signature) must not even build an installation request")
    }

    // Two-way controls, one per body: prove each extraction found real code rather than an empty
    // string, which would make the assertions above pass vacuously.
    #expect(
      bodies["func prepare() async throws {"]?.contains("leaseInstalledLanguage()") == true,
      "control: the wrapper body must be real code")
    #expect(
      bodies["func performPrepare() async throws {"]?.contains("AppleTranscriberFactory.makeModule")
        == true,
      "control: the warm-up body must be real code — this is the half that was slipping out")
  }

  /// #2080 round 3, #1988 — a prepared engine is CACHED and reused without preparing again, so
  /// whatever `prepare()` checked can be stale by the next recording. A language that went missing
  /// meanwhile surfaced far away as "No GeneralASR asset for language <x>", which read as a missing
  /// download and cost three rounds. #5167: sessions take no Apple claim; they lease the language
  /// and re-check that it is still installed, right before opening. Asserted at source because the
  /// recognizer talks to Apple's static API with no injection seam.
  @Test("Opening a session leases and re-checks the language, since a cached engine never prepares again")
  func openSessionReChecksTheLanguage() throws {
    let url = RepoRoot.url.appending(
      path: "Sources/EnviousWisprLivePreview/Engines/ApplePreviewRecognizer.swift")
    let source = Self.codeOnly(try String(contentsOf: url, encoding: .utf8))

    for signature in ["func openSession(", "func openTranscriptSession("] {
      guard let start = source.range(of: signature) else {
        Issue.record("\(signature) not found; it was renamed or moved")
        return
      }
      let rest = source[start.upperBound...]
      let end = rest.range(of: "\n  }\n")?.lowerBound ?? rest.endIndex
      let body = String(rest[..<end])

      // Control first: prove the extraction found real code, or the assertions below are vacuous.
      #expect(body.contains("startSession"), "control: \(signature) body must be real code")
      #expect(
        body.contains("leaseInstalledLanguage()"),
        "\(signature) must lease and re-check the language before opening")
      #expect(!body.contains("LocaleClaims.shared.claim("), "\(signature) takes no Apple claim")
      // A lease taken here and not handed back on the failure path is a lease that blocks Remove.
      #expect(
        body.components(separatedBy: "LocaleClaims.shared.endUse(").count - 1 == 1,
        "the failure path must end the lease; the success path transfers it to the handle")
      #expect(
        body.contains("lease: lease"),
        "success must transfer the lease to the handle, or nothing ever ends it")
    }
  }

  @Test("The only installer in the module is the catalogue the user drives")
  func onlyTheCatalogueInstalls() throws {
    let dir = RepoRoot.url.appending(path: "Sources/EnviousWisprLivePreview")
    let files =
      FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)?
      .compactMap { $0 as? URL }
      .filter { $0.pathExtension == "swift" } ?? []
    #expect(!files.isEmpty, "control: the module has Swift files to scan")

    var installers: [String] = []
    for file in files {
      let text = Self.codeOnly((try? String(contentsOf: file, encoding: .utf8)) ?? "")
      if text.contains("downloadAndInstall") { installers.append(file.lastPathComponent) }
    }
    #expect(
      installers == ["ApplePackCatalog.swift"],
      "installation must live only in the catalogue, found: \(installers)")
  }
}
