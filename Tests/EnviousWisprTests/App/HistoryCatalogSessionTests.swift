import Darwin
import EnviousWisprAppKitTestSupport
import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprAppKit
@testable import EnviousWisprStorage

@MainActor
@Suite("History catalog opens independently of the old diary reader", .tags(.productOutcome))
struct HistoryCatalogSessionTests {
  @Test("A session pages and selects saved History without fully hydrating it")
  func pagedSession() async throws {
    let root = TestTemporaryDirectory.url.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let changes = HistorySourceChanges()
    let store = TranscriptStore(directory: root.appendingPathComponent("transcripts"), historyChanges: changes)
    let meetings = MeetingStore(root: root.appendingPathComponent("Meetings"), historyChanges: changes)
    let date = Date(timeIntervalSinceReferenceDate: 750_000_000)
    for _ in 1...40 {
      try store.save(Transcript(text: "budget notes", processingTime: 0, backendType: .parakeet, createdAt: date))
    }
    let held = Transcript(text: "held until Undo", escapeRecoveredAt: Date())
    try store.savePending(held)
    let session = HistoryCatalogSession(
      changes: changes, sources: store.historyCatalogSources(meetings: meetings),
      directory: root.appendingPathComponent("catalog"))
    let coordinator = TranscriptCoordinator(store: store)
    coordinator.catalogSession = session
    #expect(coordinator.restorableHeldRow(id: held.id)?.text == "held until Undo")
    try store.delete(id: held.id)
    coordinator.startHistoryCatalog()
    await session.waitForIndexingForTesting()
    let count = try await session.itemCount(now: Date())
    #expect(count?.count == 40)

    let key = coordinator.browser.historyQueryKey(for: .dictations, state: coordinator.browser.requestedHistoryState(for: .dictations))
    let first = try #require(await coordinator.browser.historyResults(for: key))
    #expect(first.items.count == 30)
    #expect(first.catalogDayCounts?.values.first == 40)
    let next = try #require(await coordinator.browser.historyResults(for: key, extending: first))
    #expect(next.items.count == 40)
    let matching = try #require(await coordinator.browser.matchingIDs(for: first))
    #expect(Set(matching).count == 40)
    let rowID: UUID
    switch try #require(first.items.first?.id) {
    case .transcript(let id): rowID = id
    case .meeting:
      Issue.record("Dictations returned a meeting")
      return
    }
    let loaded = try #require(await coordinator.loadCatalogDetail(rowID))
    #expect(loaded.text == "budget notes")
    var state = coordinator.browser.requestedHistoryState(for: .dictations)
    let deep = try #require(next.items.last?.id)
    state.scrollAnchorID = deep
    coordinator.browser.setHistoryState(state, for: .dictations)
    let deepKey = coordinator.browser.historyQueryKey(for: .dictations, state: state)
    let restored = try #require(await coordinator.browser.historyResults(for: deepKey))
    #expect(restored.items.first?.id == deep)
    #expect(restored.newerContinuation != nil)
    let upward = try #require(await coordinator.browser.historyResults(for: deepKey, extending: restored, newer: true))
    #expect(upward.items.count == 31)
    #expect(upward.items.last?.id == deep)

    // A mutation to an unrelated row cannot cause a queued update to mistake this one for missing.
    let unrelated = Transcript(text: "new words", processingTime: 0, backendType: .parakeet)
    let imported = Transcript(text: "current import", importedFileName: "interview.m4a")
    try await coordinator.saveAndShow(imported)
    _ = try #require(await coordinator.loadCatalogDetail(imported.id))
    #expect(coordinator.textForDelivery(imported) == "current import")
    changes.begin()
    #expect(coordinator.currentRow(id: imported.id)?.text == "current import")
    changes.finish(.transcript(unrelated.id))
    try store.save(unrelated)
    #expect(coordinator.currentRow(id: imported.id)?.text == "current import")
    let current = try #require(await coordinator.loadCatalogDetail(rowID, authoritative: true))
    #expect(current.id == loaded.id)
    // Simulates an older writer replacing a previously loaded file without a newer app notice.
    try TranscriptStore(directory: root.appendingPathComponent("transcripts")).delete(id: loaded.id)
    #expect(coordinator.textForDelivery(loaded) == nil)
    let orphanID = UUID()
    let orphan = Transcript(text: "meeting transcript", meetingID: orphanID)
    try store.save(orphan)
    #expect(coordinator.rowIDs(ofMeeting: orphanID).isEmpty)
    #expect(try await coordinator.savedRowIDs(ofMeeting: orphanID) == [orphan.id])
    try await coordinator.removeRow(id: orphan.id)
    #expect(try await coordinator.savedRowIDs(ofMeeting: orphanID).isEmpty)
    let relocated = root.appendingPathComponent("transcripts-backup")
    try FileManager.default.moveItem(at: root.appendingPathComponent("transcripts"), to: relocated)
    do {
      _ = try store.historyRowReader()(loaded.id, Date())
      Issue.record("The per-ID reader reported absence while its namespace was unavailable")
    } catch is CocoaError {}
    #expect(coordinator.visibleTranscripts.map(\.id) == [imported.id])
    #expect(coordinator.historyReadFinished == false)
  }

  @Test("A payload a view holds survives browsing past the cache limit; released, it goes")
  func heldPayloadSurvivesEviction() async throws {
    let root = TestTemporaryDirectory.url.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let changes = HistorySourceChanges()
    let store = TranscriptStore(directory: root.appendingPathComponent("transcripts"), historyChanges: changes)
    let meetings = MeetingStore(root: root.appendingPathComponent("Meetings"), historyChanges: changes)
    let base = Date(timeIntervalSinceReferenceDate: 750_000_000)
    var ids: [UUID] = []
    for index in 0..<125 {
      let row = Transcript(
        text: "row \(index)", processingTime: 0, backendType: .parakeet,
        createdAt: base.addingTimeInterval(Double(index)))
      try store.save(row)
      ids.append(row.id)
    }
    let session = HistoryCatalogSession(
      changes: changes, sources: store.historyCatalogSources(meetings: meetings),
      directory: root.appendingPathComponent("catalog"))
    let coordinator = TranscriptCoordinator(store: store)
    coordinator.catalogSession = session
    coordinator.startHistoryCatalog()
    await session.waitForIndexingForTesting()

    // The oldest row, never the latest dictation the cache always keeps.
    let open = ids[0]
    _ = try #require(await coordinator.loadCatalogDetail(open))
    let hold = Task { await coordinator.holdCatalogDetail(open) }
    await Task.yield()
    #expect(coordinator.catalogDetailHoldCountForTesting(open) == 1)
    var loaded = 0
    for id in ids.dropFirst() where await coordinator.loadCatalogDetail(id) != nil { loaded += 1 }
    #expect(loaded == 124)
    #expect(session.latestDictation != open)
    #expect(coordinator.currentRow(id: open)?.text == "row 0")

    hold.cancel()
    await hold.value
    #expect(coordinator.catalogDetailHoldCountForTesting(open) == 0)
    // Released, it is the oldest entry: the next new payload pushes it out.
    _ = try #require(await coordinator.loadCatalogDetail(ids[1]))
    #expect(coordinator.currentRow(id: open) == nil)
  }

  #if DEBUG
  // MARK: - "Updating History…" stays quiet when nothing changed (#4586)

  private func sources(_ root: URL) -> (HistorySourceChanges, TranscriptStore, MeetingStore) {
    let changes = HistorySourceChanges()
    let store = TranscriptStore(directory: root.appendingPathComponent("transcripts"), historyChanges: changes)
    let meetings = MeetingStore(root: root.appendingPathComponent("Meetings"), historyChanges: changes)
    return (changes, store, meetings)
  }

  private func save(_ count: Int, into store: TranscriptStore, from start: Int = 0) throws {
    let base = Date(timeIntervalSinceReferenceDate: 750_000_000)
    for index in start..<(start + count) {
      try store.save(
        Transcript(
          text: "row \(index)", processingTime: 0, backendType: .parakeet,
          createdAt: base.addingTimeInterval(Double(index))))
    }
  }

  /// A first launch that certifies the catalog, then ends (its session is released).
  private func firstLaunch(_ root: URL, rows: Int) async throws {
    let (changes, store, meetings) = sources(root)
    try save(rows, into: store)
    let session = HistoryCatalogSession(
      changes: changes, sources: store.historyCatalogSources(meetings: meetings),
      directory: root.appendingPathComponent("catalog"))
    let coordinator = TranscriptCoordinator(store: store)
    coordinator.catalogSession = session
    coordinator.startHistoryCatalog()
    await session.waitForIndexingForTesting()
    #expect(session.status == .ready)
  }

  /// A later launch over the same folders; returns the label's whole history through the launch
  /// re-check, from the session's opt-in observer. Every source write comes before `start()`.
  private func laterLaunch(
    _ root: URL, addRows: Int = 0
  ) async throws -> (status: HistoryCatalogSession.Status, trace: [(status: HistoryCatalogSession.Status, shows: Bool)]) {
    let (changes, store, meetings) = sources(root)
    if addRows > 0 { try save(addRows, into: store, from: 10_000) }
    let session = HistoryCatalogSession(
      changes: changes, sources: store.historyCatalogSources(meetings: meetings),
      directory: root.appendingPathComponent("catalog"))
    let coordinator = TranscriptCoordinator(store: store)
    coordinator.catalogSession = session
    var trace: [(status: HistoryCatalogSession.Status, shows: Bool)] = []
    session.updatingStateForTesting = { trace.append(($0, $1)) }
    defer { session.updatingStateForTesting = nil }
    coordinator.startHistoryCatalog()
    await session.waitForIndexingForTesting()
    return (session.status, trace)
  }

  /// Every sync at `.updating` shows the label: a certifying publish sets `.ready` before it clears
  /// the label, so no sync sees `.updating` with the label already off.
  private static func shownUntilCertified(_ trace: [(status: HistoryCatalogSession.Status, shows: Bool)]) -> Bool {
    trace.allSatisfy { $0.status != .updating || $0.shows }
  }

  private func root() -> URL {
    TestTemporaryDirectory.url.appendingPathComponent(UUID().uuidString, isDirectory: true)
  }

  @Test("Relaunching over a certified catalog with nothing changed never shows the updating label")
  func quietRelaunch() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    try await firstLaunch(root, rows: 5)
    let launch = try await laterLaunch(root)
    #expect(launch.status == .ready)
    #expect(launch.trace.isEmpty == false)
    #expect(launch.trace.allSatisfy { $0.shows == false }, "the label never showed: \(launch.trace.map(\.shows))")
    // The authority status still goes updating then ready.
    #expect(launch.trace.first?.status == .updating)
    #expect(launch.trace.last?.status == .ready)
  }

  @Test("A missing catalog shows the label once detected until certified")
  func missingCatalogShows() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let (changes, store, meetings) = sources(root)
    try save(5, into: store)
    let session = HistoryCatalogSession(
      changes: changes, sources: store.historyCatalogSources(meetings: meetings),
      directory: root.appendingPathComponent("catalog"))
    let coordinator = TranscriptCoordinator(store: store)
    coordinator.catalogSession = session
    var trace: [(status: HistoryCatalogSession.Status, shows: Bool)] = []
    session.updatingStateForTesting = { trace.append(($0, $1)) }
    defer { session.updatingStateForTesting = nil }
    coordinator.startHistoryCatalog()
    await session.waitForIndexingForTesting()
    #expect(session.status == .ready)
    #expect(trace.first.map { $0.status == .updating && $0.shows } == true, "\(trace.map(\.shows))")
    #expect(Self.shownUntilCertified(trace), "shown until certified: \(trace.map(\.shows))")
    #expect(trace.last.map { $0.status == .ready && $0.shows == false } == true)
    #expect(session.showsUpdating == false)
  }

  @Test("Rows changed since the last launch show the label while they apply, then clear it")
  func changedRowsShow() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    try await firstLaunch(root, rows: 5)
    let launch = try await laterLaunch(root, addRows: 33)
    #expect(launch.status == .ready)
    #expect(launch.trace.contains { $0.status == .updating && $0.shows }, "shown while rows apply: \(launch.trace.map(\.shows))")
    #expect(launch.trace.last.map { $0.status == .ready && $0.shows == false } == true)
  }

  @Test(
    "A new dictation saved after launch that certifies in one publish never shows the label",
    .timeLimit(.minutes(1)))
  func backgroundRefreshStaysQuiet() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let (changes, store, meetings) = sources(root)
    try save(5, into: store)
    let session = HistoryCatalogSession(
      changes: changes, sources: store.historyCatalogSources(meetings: meetings),
      directory: root.appendingPathComponent("catalog"))
    let coordinator = TranscriptCoordinator(store: store)
    coordinator.catalogSession = session
    coordinator.startHistoryCatalog()
    await session.waitForIndexingForTesting()
    #expect(session.status == .ready)
    var trace: [(status: HistoryCatalogSession.Status, shows: Bool)] = []
    session.updatingStateForTesting = { trace.append(($0, $1)) }
    defer { session.updatingStateForTesting = nil }
    let revision = session.revision
    try save(1, into: store, from: 20_000)
    // Wait for a content publish (the admitted notice can wake a notice wait before the settled
    // one queues the pass), then for the pass to end.
    while session.revision == revision, !Task.isCancelled {
      await session.waitForChange(revision: revision, notices: session.noticeCount)
    }
    try #require(!Task.isCancelled, "the background refresh did not publish")
    await session.waitForIndexingForTesting()
    let count = try await session.itemCount(now: Date())
    #expect(count?.count == 6, "the new dictation reached the catalog")
    #expect(session.status == .ready)
    #expect(trace.isEmpty == false, "the background pass published")
    #expect(trace.allSatisfy { $0.shows == false }, "the label never showed: \(trace.map(\.shows))")
  }

  @Test(
    "An outside notice for a dictation that did not change never shows the label",
    .timeLimit(.minutes(1)), arguments: [false, true])
  func unchangedNoticeStaysQuiet(throughSymlinkedParent: Bool) async throws {
    let created = root()
    var sessionClosed = true
    defer { if sessionClosed { try? FileManager.default.removeItem(at: created) } }
    // Resolve the temporary folder's symlinked /var first: a scoped refresh names a file by the
    // path the notice carries, and its saved proof is keyed by the path the scan found.
    try FileManager.default.createDirectory(at: created, withIntermediateDirectories: true)
    // `resolvingSymlinksInPath` maps /private/var back to /var, so ask the system for the real path.
    let resolved = try #require(realpath(created.path, nil))
    defer { free(resolved) }
    var root = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    if throughSymlinkedParent {
      // #4689: the same store reached through a symlinked parent. Enumeration returns the real
      // path while a scoped refresh keeps the alias, so one file must still have one path.
      let alias = created.appendingPathComponent("alias", isDirectory: true)
      try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
      root = alias
    }
    let (changes, store, meetings) = sources(root)
    try save(5, into: store)
    let known = Transcript(
      text: "known row", processingTime: 0, backendType: .parakeet,
      createdAt: Date(timeIntervalSinceReferenceDate: 751_000_000))
    try store.save(known)
    // Files written moments ago are re-read until they age (their proofs change while they are
    // fresh), which is real row work. Age every saved file so this notice names an unchanged one.
    let transcripts = root.appendingPathComponent("transcripts")
    let files = try FileManager.default.contentsOfDirectory(at: transcripts, includingPropertiesForKeys: nil)
    for file in files {
      try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSinceNow: -86_400)], ofItemAtPath: file.path)
    }
    let catalogSources = store.historyCatalogSources(meetings: meetings)
    let scanned = try catalogSources.paths(requireMeetings: false).map(\.path)
    let scoped = try #require(catalogSources.path(for: .transcript(known.id))).path
    #expect(scanned.contains(scoped), "scan and scoped refresh name one file differently: \(scoped)")
    if !throughSymlinkedParent {
      let old = try #require(files.first { $0.lastPathComponent == "\(known.id.uuidString).json" })
      #expect(scanned.contains { $0.utf8.elementsEqual(old.path.utf8) }, "a plain root keeps its path bytes")
    }
    let session = HistoryCatalogSession(
      changes: changes, sources: catalogSources,
      directory: root.appendingPathComponent("catalog"))
    let coordinator = TranscriptCoordinator(store: store)
    coordinator.catalogSession = session
    coordinator.startHistoryCatalog()
    await session.waitForIndexingForTesting()
    #expect(session.status == .ready)
    var trace: [(status: HistoryCatalogSession.Status, shows: Bool)] = []
    session.updatingStateForTesting = { trace.append(($0, $1)) }
    defer { session.updatingStateForTesting = nil }
    let notices = session.noticeCount
    // Another process "touched" the dictation without changing what History shows: it names the
    // row, but the scoped refresh finds the same key and the same source proof.
    changes.externalChange(.transcript(known.id))
    while session.noticeCount == notices, !Task.isCancelled {
      await session.waitForChange(revision: session.revision, notices: notices)
    }
    let reached = !Task.isCancelled
    await session.waitForIndexingForTesting()
    let status = session.status
    // Close the catalog handle before the fixture folder and its symlink are removed (#5023).
    let closed = await session.closeForTesting()
    sessionClosed = closed
    try #require(closed, "the session did not close; the fixture is left in place")
    try #require(reached, "the notice did not reach the session")
    #expect(status == .ready)
    #expect(trace.isEmpty == false, "the scoped refresh ran and reported")
    #expect(trace.allSatisfy { $0.shows == false }, "the label never showed: \(trace.map(\.shows))")
  }

  @Test("One dictation restored while the app was closed shows the label before it is applied")
  func oneChangedRowShows() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    try await firstLaunch(root, rows: 5)
    let launch = try await laterLaunch(root, addRows: 1)
    #expect(launch.status == .ready)
    #expect(launch.trace.contains { $0.status == .updating && $0.shows }, "shown before certification: \(launch.trace.map(\.shows))")
    #expect(launch.trace.last.map { $0.status == .ready && $0.shows == false } == true)
  }

  @Test(
    "A catalog found corrupt by a background pass, or first by a list read, shows the label during the repair, then clears it",
    .timeLimit(.minutes(1)), arguments: [false, true])
  func corruptCatalogRepairShows(listReadFindsIt: Bool) async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let (changes, store, meetings) = sources(root)
    try save(5, into: store)
    let session = HistoryCatalogSession(
      changes: changes, sources: store.historyCatalogSources(meetings: meetings),
      directory: root.appendingPathComponent("catalog"))
    // No coordinator: its own read of the list races the pass to the damage (#4788).
    session.start()
    await session.waitForIndexingForTesting()
    #expect(session.status == .ready)
    var trace: [(status: HistoryCatalogSession.Status, shows: Bool)] = []
    session.updatingStateForTesting = { trace.append(($0, $1)) }
    defer { session.updatingStateForTesting = nil }
    // Damage the database the open session holds, then let one reader find it. A list read starts
    // the repair itself; a pass reports the catalog unavailable first.
    let database = root.appendingPathComponent("catalog").appendingPathComponent("history.sqlite")
    let handle = try FileHandle(forWritingTo: database)
    try handle.write(contentsOf: Data(repeating: 0x41, count: 8_192))
    try handle.close()
    let revision = session.revision
    if listReadFindsIt {
      await #expect(throws: (any Error).self) { try await session.page(.init(tab: .dictations)) }
    } else {
      try save(1, into: store, from: 30_000)
    }
    while session.revision == revision, !Task.isCancelled {
      await session.waitForChange(revision: revision, notices: session.noticeCount)
    }
    try #require(!Task.isCancelled, "the damage was not published")
    // The error schedules the repair a moment later; wait for the catalog to certify again.
    while session.status != .ready, !Task.isCancelled {
      await session.waitForChange(revision: session.revision, notices: session.noticeCount)
    }
    try #require(!Task.isCancelled, "the repair did not certify")
    await session.waitForIndexingForTesting()
    #expect(
      listReadFindsIt || trace.contains { $0.status == .unavailable },
      "the pass found the damage: \(trace.map(\.status))")
    let found = try #require(trace.firstIndex { $0.status != .ready }, "the damage was published")
    #expect(
      trace[found...].prefix { $0.status != .ready }
        .allSatisfy { $0.shows || (listReadFindsIt && $0.status == .unavailable) },
      "the label shows through the repair: \(trace.map { "\($0.status) \($0.shows)" })")
    #expect(session.status == .ready)
    #expect(session.showsUpdating == false)
  }

  @Test(
    "A repair that drains with an unreadable source does not leave the label on",
    .timeLimit(.minutes(1)))
  func drainedRepairDoesNotStick() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    let (changes, store, meetings) = sources(root)
    try save(5, into: store)
    let session = HistoryCatalogSession(
      changes: changes, sources: store.historyCatalogSources(meetings: meetings),
      directory: root.appendingPathComponent("catalog"))
    let coordinator = TranscriptCoordinator(store: store)
    coordinator.catalogSession = session
    coordinator.startHistoryCatalog()
    await session.waitForIndexingForTesting()
    #expect(session.status == .ready)
    var trace: [(status: HistoryCatalogSession.Status, shows: Bool)] = []
    session.updatingStateForTesting = { trace.append(($0, $1)) }
    defer { session.updatingStateForTesting = nil }
    // One source can no longer be read, so the rebuilt catalog can never certify.
    let transcripts = root.appendingPathComponent("transcripts")
    let unreadable = try #require(
      try FileManager.default.contentsOfDirectory(at: transcripts, includingPropertiesForKeys: nil)
        .first { $0.pathExtension == "json" })
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: unreadable.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: unreadable.path) }
    let database = root.appendingPathComponent("catalog").appendingPathComponent("history.sqlite")
    let handle = try FileHandle(forWritingTo: database)
    try handle.write(contentsOf: Data(repeating: 0x41, count: 8_192))
    try handle.close()
    let revision = session.revision
    try save(1, into: store, from: 40_000)
    while session.revision == revision, !Task.isCancelled {
      await session.waitForChange(revision: revision, notices: session.noticeCount)
    }
    // The retry runs the repair a moment later; wait until the label was shown and then cleared.
    func clearedAfterShown() -> Bool {
      guard let first = trace.firstIndex(where: { $0.shows }) else { return false }
      return trace[first...].contains { !$0.shows }
    }
    while !clearedAfterShown(), !Task.isCancelled {
      await session.waitForIndexingForTesting()
      if clearedAfterShown() { break }
      await session.waitForChange(revision: session.revision, notices: session.noticeCount)
    }
    try #require(!Task.isCancelled, "the label never cleared after the repair drained")
    await session.waitForIndexingForTesting()
    #expect(session.status == .unavailable, "the unreadable source keeps the catalog unavailable")
    #expect(session.showsUpdating == false, "the label is not stuck: \(trace.map { "\($0.status) \($0.shows)" })")
  }

  @Test("A damaged catalog is rebuilt with the label shown until certified")
  func damagedCatalogShows() async throws {
    let root = root()
    defer { try? FileManager.default.removeItem(at: root) }
    try await firstLaunch(root, rows: 5)
    let catalog = root.appendingPathComponent("catalog")
    for name in ["history.sqlite-wal", "history.sqlite-shm"] {
      try? FileManager.default.removeItem(at: catalog.appendingPathComponent(name))
    }
    try Data(repeating: 0x41, count: 4_096).write(to: catalog.appendingPathComponent("history.sqlite"))
    let launch = try await laterLaunch(root)
    #expect(launch.status == .ready)
    #expect(launch.trace.first.map { $0.status == .updating && $0.shows } == true, "\(launch.trace.map(\.shows))")
    #expect(Self.shownUntilCertified(launch.trace), "shown until certified: \(launch.trace.map(\.shows))")
    #expect(launch.trace.last.map { $0.status == .ready && $0.shows == false } == true)
  }

  @Test("An aliased catalog replaces its legacy scan key without losing the card (#4689)")
  func aliasedCatalogUpgrade() async throws {
    let fixture = root()
    defer { try? FileManager.default.removeItem(at: fixture) }
    let physical = fixture.appendingPathComponent("physical", isDirectory: true)
    try FileManager.default.createDirectory(at: physical, withIntermediateDirectories: true)
    let alias = fixture.appendingPathComponent("alias", isDirectory: true)
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: physical)
    let (_, store, meetings) = sources(alias)
    let row = Transcript(text: "saved card", processingTime: 0, backendType: .parakeet)
    try store.save(row)
    let input = store.historyCatalogSources(meetings: meetings)
    let path = try #require(input.path(for: .transcript(row.id)))
    let real = try #require(realpath(path.path, nil))
    defer { free(real) }
    let legacy = String(cString: real)
    try #require(legacy != path.path)
    let catalog = try HistoryCatalog(
      directory: fixture.appendingPathComponent("catalog"), projectionContext: "test")
    let project: @Sendable (HistoryCatalogSources.Saved) -> HistoryCatalog.Projection? = { saved in
      saved.transcript.map { row in
        HistoryCatalog.Projection(
          summary: .init(
            key: .init(tab: .dictations, id: row.id), date: row.createdAt, preview: row.text,
            sources: saved.versions),
          searchableFields: [row.text])
      }
    }
    let seed = try #require(input.snapshot(of: path, at: Date()).saved.flatMap(project))
    // A pre-fix catalog: only the resolved key exists; the embedded proofs name the configured path.
    try await catalog.apply(
      [seed], removing: [],
      recording: [.init(path: legacy, versions: seed.summary.sources, key: seed.summary.key)])
    let before = try await catalog.page(.init(tab: .dictations)) { try $0.sourcesStillMatch() }
    try #require(before.summaries.map(\.key.id) == [row.id])
    _ = try await HistoryCatalogReconciliation(catalog: catalog, sources: input, project: project)
      .reconcile()
    let after = try await catalog.page(.init(tab: .dictations)) { try $0.sourcesStillMatch() }
    #expect(after.summaries.map(\.key.id) == [row.id])
    #expect(try await catalog.sourceProgress().keys.sorted() == [path.path])
  }
  #endif
}
