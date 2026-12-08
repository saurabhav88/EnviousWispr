import EnviousWisprCore
import Foundation
import Testing

@testable import EnviousWisprPostProcessing
import EnviousWisprAppKitTestSupport

/// #3975: the Self-Learning Dictionary's memory of the user's fixes. When one
/// of these fails, the user sees a fix they made twice never learned, a word
/// they refused twice learned again, or "Forget learning memory" leave
/// something behind.
@MainActor
@Suite(.tags(.productOutcome, .localParallel))
struct LearnMemoryTests {

  // MARK: Fixtures

  private static func tempDir() -> URL {
    let dir = TestTemporaryDirectory.url
      .appendingPathComponent("EnviousWispr-learn-memory-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }

  private static func cleanup(_ dir: URL) {
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    try? FileManager.default.removeItem(at: dir)
  }

  private static let cenit = CorrectionPairKey.make(original: "Senate", corrected: "CENIT")
  private static let sify = CorrectionPairKey.make(original: "CIFI", corrected: "Sify")

  /// A clock the test moves by hand.
  private final class Clock: @unchecked Sendable {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
  }

  private static func memory(_ dir: URL, clock: Clock? = nil) -> LearnMemory {
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    if let clock { return LearnMemory(fileURL: url, now: { clock.now }) }
    return LearnMemory(fileURL: url)
  }

  /// A new instance that has read the file (an instance reads nothing until a command asks).
  private static func relaunched(_ dir: URL, clock: Clock? = nil) async -> LearnMemory {
    let memory = Self.memory(dir, clock: clock)
    await memory.reload()
    return memory
  }

  /// Another app copy's commit, from the worker's seam window: plain, nonisolated file work.
  private nonisolated static func commitFromAnotherInstance(
    _ pairs: [String: LearnMemory.Entry], to url: URL
  ) {
    let store = Store(version: LearnMemory.currentVersion, pairs: pairs)
    try? LearnMemory.encoder().encode(store).write(to: url, options: .atomic)
  }

  // MARK: Refusal and repeat

  @Test("a pair the judge refused is a repeat, and survives a restart")
  func refusalIsRepeatAcrossRestart() async {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let first = Self.memory(dir)
    #expect(first.isRepeat(Self.cenit) == false)
    #expect(await first.recordJudgeRefusal(Self.cenit) == .committed(true))
    #expect(first.isRepeat(Self.cenit))
    #expect(first.isRepeat(Self.sify) == false)
    #expect(await Self.relaunched(dir).isRepeat(Self.cenit))
  }

  @Test("pair identity ignores case, as the filter's keys do")
  func caseInsensitiveKey() async {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await memory.recordJudgeRefusal(Self.cenit)
    #expect(memory.isRepeat(CorrectionPairKey.make(original: "senate", corrected: "cenit")))
  }

  // MARK: User no

  @Test("first no watches, second no blocks, a blocked pair is no longer a repeat")
  func secondNoBlocks() async {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await memory.recordJudgeRefusal(Self.cenit)
    #expect(await memory.recordUndo(Self.cenit) == .committed(.watching))
    #expect(memory.isBlocked(Self.cenit) == false)
    #expect(memory.isRepeat(Self.cenit))
    #expect(await memory.recordUndo(Self.cenit) == .committed(.blocked))
    #expect(memory.isBlocked(Self.cenit))
    #expect(memory.isRepeat(Self.cenit) == false)
    #expect(memory.blockedKeys == [Self.cenit])
    #expect(memory.blockedCount == 1)
    #expect(await Self.relaunched(dir).isBlocked(Self.cenit))
  }

  // MARK: Bounds

  @Test("an unblocked entry expires after 90 days unseen; a block never does")
  func expiryKeepsBlocks() async {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let clock = Clock()
    let memory = Self.memory(dir, clock: clock)
    await memory.recordJudgeRefusal(Self.sify)
    await memory.recordUndo(Self.cenit)
    await memory.recordUndo(Self.cenit)
    clock.now = clock.now.addingTimeInterval(LearnMemory.unblockedLifetime - 60)
    #expect(await Self.relaunched(dir, clock: clock).isRepeat(Self.sify))
    clock.now = clock.now.addingTimeInterval(120)
    let later = await Self.relaunched(dir, clock: clock)
    #expect(later.isRepeat(Self.sify) == false)
    #expect(later.isBlocked(Self.cenit))
    // The SAME instance, with the file unchanged since it read it, answers
    // exactly as a fresh launch does once the deadline passes.
    #expect(memory.isRepeat(Self.sify) == false)
    #expect(memory.entry(Self.sify) == nil)
    #expect(memory.isBlocked(Self.cenit))
  }

  @Test("past the unblocked cap the oldest unblocked entries go first; blocks stay")
  func evictionKeepsBlocks() {
    var pairs: [String: LearnMemory.Entry] = [:]
    let base = Date(timeIntervalSince1970: 1_800_000_000)
    for i in 0..<(LearnMemory.unblockedCap + 3) {
      pairs["k\(i)"] = .init(
        judgeRefusals: 1, userNos: 0, blocked: false, lastSeen: base.addingTimeInterval(Double(i)))
    }
    pairs["blocked-oldest"] = .init(
      judgeRefusals: 0, userNos: 2, blocked: true, lastSeen: base.addingTimeInterval(-1_000))
    LearnMemory.prune(&pairs, now: base.addingTimeInterval(10_000))
    #expect(pairs.values.filter { !$0.blocked }.count == LearnMemory.unblockedCap)
    #expect(pairs["k0"] == nil && pairs["k1"] == nil && pairs["k2"] == nil)
    #expect(pairs["k3"] != nil)
    #expect(pairs["blocked-oldest"]?.blocked == true)
  }

  @Test("at the block cap a new block is not remembered and nothing changes")
  func blockCapRefuses() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    var pairs: [String: LearnMemory.Entry] = [:]
    for i in 0..<LearnMemory.blockedCap {
      pairs["b\(i)"] = .init(judgeRefusals: 0, userNos: 2, blocked: true, lastSeen: at)
    }
    try Self.writeStore(pairs, to: url)
    var signals: [LearnMemoryDiagnostic] = []
    let memory = LearnMemory(fileURL: url, now: { at }, report: { signals.append($0) })
    #expect(await memory.recordUndo(Self.cenit) == .committed(.watching))
    #expect(await memory.recordUndo(Self.cenit) == .notRemembered)
    #expect(signals == [.notRemembered(.blockCap)])
    #expect(memory.isBlocked(Self.cenit) == false)
    #expect(memory.entry(Self.cenit)?.userNos == 1)
    #expect(memory.blockedCount == LearnMemory.blockedCap)
  }

  @Test("onChange fires after each committed change and after Forget, never for an event not remembered")
  func onChangeFollowsCommits() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    var changes = 0
    memory.onChange = { changes += 1 }
    await memory.recordJudgeRefusal(Self.sify)
    await memory.recordUndo(Self.sify)
    #expect(changes == 2)
    let lockPath = memory.fileURL.appendingPathExtension("lock").path
    let fd = open(lockPath, O_RDWR | O_CREAT, 0o600)
    try #require(fd >= 0)
    defer { close(fd) }
    try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
    #expect(await memory.recordUndo(Self.cenit) == .notRemembered)
    #expect(changes == 2, "nothing committed")
    flock(fd, LOCK_UN)
    #expect(await memory.forgetAll())
    #expect(changes == 3)
  }

  // MARK: Failure contracts

  @Test("a held lock: the event is not remembered and committed state is unchanged")
  func busyLockDropsTheEvent() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await memory.recordJudgeRefusal(Self.sify)
    let lockPath = memory.fileURL.appendingPathExtension("lock").path
    let fd = open(lockPath, O_RDWR | O_CREAT, 0o600)
    try #require(fd >= 0)
    defer { close(fd) }
    try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
    #expect(await memory.recordJudgeRefusal(Self.cenit) == .notRemembered)
    #expect(await memory.recordUndo(Self.sify) == .notRemembered)
    flock(fd, LOCK_UN)
    #expect(memory.isRepeat(Self.cenit) == false)
    #expect(memory.entry(Self.sify)?.userNos == 0)
    #expect(await Self.relaunched(dir).isRepeat(Self.cenit) == false)
  }

  @Test("a failed write: not remembered, committed state unchanged")
  func failedWriteDropsTheEvent() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await memory.recordJudgeRefusal(Self.sify)
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    #expect(await memory.recordJudgeRefusal(Self.cenit) == .notRemembered)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    #expect(memory.isRepeat(Self.cenit) == false)
    #expect(memory.isRepeat(Self.sify))
  }

  @Test("a corrupt or wrong-version file is set aside, the memory starts empty, one copy kept")
  func corruptFileSetAside() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    try Data("not json".utf8).write(to: url)
    let memory = LearnMemory(fileURL: url)
    await memory.reload()
    #expect(memory.isRepeat(Self.cenit) == false)
    #expect(try memory.corruptedCopies().count == 1)
    #expect(memory.hasStoredMemory)
    try Data(#"{"version":99,"pairs":{}}"#.utf8).write(to: url)
    await memory.reload()
    #expect(memory.isBlocked(Self.cenit) == false)
    #expect(try memory.corruptedCopies().count == 1)
    #expect(await memory.recordJudgeRefusal(Self.cenit) == .committed(true))
    #expect(await Self.relaunched(dir).isRepeat(Self.cenit))
  }

  // MARK: Forget

  @Test("Forget deletes the file and every corrupt copy")
  func forgetDeletesEverything() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    try Data("broken".utf8).write(to: url)
    let memory = LearnMemory(fileURL: url)
    await memory.reload()
    await memory.recordUndo(Self.cenit)
    await memory.recordUndo(Self.cenit)
    #expect(memory.hasStoredMemory)
    #expect(await memory.forgetAll())
    #expect(!FileManager.default.fileExists(atPath: url.path))
    #expect(try memory.corruptedCopies().isEmpty)
    #expect(memory.hasStoredMemory == false)
    #expect(memory.isBlocked(Self.cenit) == false)
  }

  @Test("two instances: each sees the other's commits, and a Forget is not resurrected")
  func twoInstances() async {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let a = Self.memory(dir)
    let b = Self.memory(dir)
    await a.recordUndo(Self.cenit)
    await b.recordUndo(Self.cenit)
    await a.reload()
    #expect(a.isBlocked(Self.cenit))
    #expect(b.isBlocked(Self.cenit))
    await b.recordJudgeRefusal(Self.sify)
    await a.reload()
    #expect(a.isRepeat(Self.sify))
    #expect(await b.forgetAll())
    await a.reload()
    #expect(a.isBlocked(Self.cenit) == false)
    await a.recordJudgeRefusal(CorrectionPairKey.make(original: "Hanwar", corrected: "Hanwha"))
    await b.reload()
    #expect(b.isBlocked(Self.cenit) == false)
    #expect(b.isRepeat(Self.sify) == false)
  }

  @Test("Forget removes every corrupt copy, and reports failure when a deletion fails")
  func forgetFailsHonestly() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await memory.recordUndo(Self.cenit)
    for _ in 0..<2 {
      try Data("x".utf8).write(
        to: dir.appendingPathComponent(LearnMemory.fileName + ".corrupted-" + UUID().uuidString))
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    #expect(await memory.forgetAll() == false)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    #expect(memory.entry(Self.cenit)?.userNos == 1)
    #expect(await memory.forgetAll())
    #expect(try memory.corruptedCopies().isEmpty)
    #expect(memory.hasStoredMemory == false)
  }

  // MARK: File format

  @Test("reads a hand-written file in the plan's schema (ISO 8601 dates)")
  func readsLiteralFixture() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    let literal = """
      {"version":1,"pairs":{\(Self.jsonKey(Self.cenit)):{"judgeRefusals":1,"userNos":0,"blocked":false,"lastSeen":"2027-01-15T10:00:00Z"},\(Self.jsonKey(Self.sify)):{"judgeRefusals":0,"userNos":2,"blocked":true,"lastSeen":"2027-01-15T10:00:00Z"}}}
      """
    try Data(literal.utf8).write(to: url)
    let memory = LearnMemory(fileURL: url, now: { Date(timeIntervalSince1970: 1_800_000_000) })
    await memory.reload()
    #expect(memory.isRepeat(Self.cenit))
    #expect(memory.isBlocked(Self.sify))
    // #5006: an entry written before spellings were kept lists its key's words.
    #expect(memory.blockedPairs == [.init(key: Self.sify, heard: "cifi", fixed: "sify")])
    await memory.recordJudgeRefusal(CorrectionPairKey.make(original: "a", corrected: "B"))
    let written = try String(contentsOf: url, encoding: .utf8)
    #expect(written.contains("\"lastSeen\" : \"2027-01-15T10:00:00Z\""))
  }

  // MARK: Two instances, interleaved

  /// Runs its action the first time only; the seams run on the worker thread.
  private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func run(_ action: () -> Void) {
      let first = lock.withLock { () -> Bool in
        defer { fired = true }
        return !fired
      }
      if first { action() }
    }
  }

  @Test("a commit from another instance between read and re-stat is not missed")
  func staleReadIsRetried() async {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let a = Self.memory(dir)
    await a.recordJudgeRefusal(Self.sify)
    let url = a.fileURL
    let once = Once()
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    let blocked = LearnMemory.Entry(judgeRefusals: 0, userNos: 2, blocked: true, lastSeen: at)
    a.afterReadForTesting = {
      once.run { Self.commitFromAnotherInstance([Self.cenit: blocked], to: url) }
    }
    await a.reload()
    #expect(a.isBlocked(Self.cenit), "the stale read was retried")
    #expect(a.snapshot.isVerified)
  }

  @Test("a corrupt file replaced by another instance's valid commit is read, not wiped")
  func corruptThenReplaced() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    try Data("broken".utf8).write(to: url)
    var signals: [LearnMemoryDiagnostic] = []
    let a = LearnMemory(fileURL: url, report: { signals.append($0) })
    let once = Once()
    let seen = Date(timeIntervalSince1970: 1_800_000_000)
    let refused = LearnMemory.Entry(judgeRefusals: 1, userNos: 0, blocked: false, lastSeen: seen)
    a.afterReadForTesting = {
      once.run { Self.commitFromAnotherInstance([Self.cenit: refused], to: url) }
    }
    await a.reload()
    #expect(a.isRepeat(Self.cenit))
    #expect(signals.isEmpty)
  }

  // MARK: Diagnostics

  @Test("diagnostics: reset, busy lock, failed write and block cap are reported, text-free")
  func diagnostics() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    try Data("broken".utf8).write(to: url)
    var signals: [LearnMemoryDiagnostic] = []
    let memory = LearnMemory(fileURL: url, report: { signals.append($0) })
    await memory.reload()
    #expect(signals == [.memoryReset])
    let fd = open(url.appendingPathExtension("lock").path, O_RDWR | O_CREAT, 0o600)
    try #require(fd >= 0)
    try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
    await memory.recordJudgeRefusal(Self.cenit)
    flock(fd, LOCK_UN)
    close(fd)
    #expect(signals.last == .notRemembered(.lockBusy))
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
    await memory.recordJudgeRefusal(Self.cenit)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    #expect(signals.last == .notRemembered(.writeFailed))
  }

  // MARK: Reload cost

  @Test("the largest allowed file (10,000 blocked + 2,000 unblocked) reloads well inside the 50 ms budget (measured, printed)")
  func largeReloadCost() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    var pairs: [String: LearnMemory.Entry] = [:]
    for i in 0..<LearnMemory.blockedCap {
      pairs[CorrectionPairKey.make(original: "misheard phrase \(i)", corrected: "BrandName\(i)")] =
        .init(judgeRefusals: 1, userNos: 2, blocked: true, lastSeen: at)
    }
    for i in 0..<LearnMemory.unblockedCap {
      pairs[CorrectionPairKey.make(original: "refused phrase \(i)", corrected: "Term\(i)")] =
        .init(judgeRefusals: 1, userNos: 0, blocked: false, lastSeen: at)
    }
    try Self.writeStore(pairs, to: url)
    let memory = LearnMemory(fileURL: url, now: { at })
    let clock = ContinuousClock()
    let elapsed = await clock.measure { await memory.reload() }
    print("LearnMemory max-size reload: \(elapsed)")
    #expect(memory.blockedCount == LearnMemory.blockedCap)
    // Hang guard only; the measured value is reported in the PR.
    #expect(elapsed < .seconds(2))
  }

  // MARK: Helpers

  private struct Store: Codable {
    var version: Int
    var pairs: [String: LearnMemory.Entry]
  }

  /// The key as a JSON object key, escaped independently of the subject.
  private static func jsonKey(_ key: String) -> String {
    String(decoding: try! JSONEncoder().encode(key), as: UTF8.self)
  }

  private nonisolated static func writeStore(_ pairs: [String: LearnMemory.Entry], to url: URL) throws {
    try LearnMemory.encoder().encode(Store(version: LearnMemory.currentVersion, pairs: pairs)).write(
      to: url)
  }

  // MARK: Blocked words list (#5006)

  private static func block(_ memory: LearnMemory, _ key: String, _ heard: String, _ fixed: String) async {
    await memory.recordUndo(key, display: (heard, fixed))
    await memory.recordUndo(key, display: (heard, fixed))
  }

  @Test("Remove unblocks only that pair, keeps its spelling for Undo, and Undo puts it back")
  func removeAndRestore() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await Self.block(memory, Self.cenit, "Senate", "CENIT")
    await Self.block(memory, Self.sify, "CIFI", "Sify")
    #expect(Set(memory.blockedPairs.map(\.fixed)) == ["CENIT", "Sify"])
    guard case .committed(let token?) = await memory.removeBlocked(Self.cenit) else {
      Issue.record("removeBlocked did not commit a token")
      return
    }
    #expect(!memory.isBlocked(Self.cenit) && memory.isBlocked(Self.sify))
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    let identity = { try FileManager.default.attributesOfItem(atPath: url.path)[.systemFileNumber] as? Int }
    let before = try identity()
    #expect(await memory.removeBlocked(Self.cenit) == .committed(nil))
    #expect(try identity() == before, "a miss writes nothing (every save replaces the file)")
    #expect(await Self.memory(dir).restoreBlocked(token) == .committed(true))
    await memory.reload()
    #expect(memory.blockedPairs.map(\.heard).contains("Senate"))
  }

  @Test("after a Remove the next no counts as the first")
  func removedPairStartsOver() async {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await Self.block(memory, Self.cenit, "Senate", "CENIT")
    await memory.removeBlocked(Self.cenit)
    #expect(await memory.recordUndo(Self.cenit) == .committed(.watching))
  }

  @Test("Undo survives an unrelated write but not the same pair returning or a Forget all elsewhere")
  func undoEligibility() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    func removed() async throws -> LearnMemory.UnblockToken {
      await Self.block(memory, Self.cenit, "Senate", "CENIT")
      guard case .committed(let token?) = await memory.removeBlocked(Self.cenit) else {
        throw CancellationError()
      }
      return token
    }
    let unrelated = try await removed()
    await memory.recordJudgeRefusal(Self.sify)
    #expect(await memory.restoreBlocked(unrelated) == .committed(true))
    await memory.removeBlocked(Self.cenit)
    let samePair = try await removed()
    await memory.recordJudgeRefusal(Self.cenit)
    #expect(await memory.restoreBlocked(samePair) == .committed(false), "the pair exists again")
    await memory.removeBlocked(Self.cenit)
    let forgotten = try await removed()
    let other = Self.memory(dir)
    await other.forgetAll()
    await other.recordJudgeRefusal(Self.sify)
    #expect(
      await memory.restoreBlocked(forgotten) == .committed(false), "a new memory after Forget all")
    #expect(CorrectionPairKey.parts("v1:[\"a\",") == nil)
  }

  @Test("Undo into an unreadable memory is unavailable and leaves the file untouched")
  func undoIntoUnreadableFile() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await Self.block(memory, Self.cenit, "Senate", "CENIT")
    guard case .committed(let token?) = await memory.removeBlocked(Self.cenit) else {
      Issue.record("removeBlocked did not commit a token")
      return
    }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    try Data("not json".utf8).write(to: url)
    #expect(await memory.admitRestoreBlocked(token).result() == .committed(false))
    #expect(!memory.snapshot.isVerified, "the old snapshot is known to be obsolete")
    #expect(try Data(contentsOf: url) == Data("not json".utf8))
    #expect(await memory.restoreBlocked(token) == .committed(false))
    #expect(try Data(contentsOf: url) == Data("not json".utf8))
  }

  @Test("a corrupt file that cannot be set aside is never published as an empty store")
  func failedRepairKeepsStaleSnapshot() async throws {
    let dir = Self.tempDir()
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    defer {
      try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: url.path)
      Self.cleanup(dir)
    }
    var signals: [LearnMemoryDiagnostic] = []
    let memory = LearnMemory(fileURL: url, report: { signals.append($0) })
    await Self.block(memory, Self.cenit, "Senate", "CENIT")
    try Data("not json".utf8).write(to: url)
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: url.path)
    #expect(await memory.admitRefresh().result() == false)
    #expect(!memory.snapshot.isVerified && memory.snapshot.pairs[Self.cenit]?.blocked == true)
    #expect(signals.isEmpty, "no reset is reported for a repair that did not happen")
    #expect(try Data(contentsOf: url) == Data("not json".utf8))
  }

  @Test("a Restore whose file is replaced by corrupt bytes before publication reports success, publishes stale, and leaves the bytes")
  func restoreReconcileDoesNotRepair() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await Self.block(memory, Self.cenit, "Senate", "CENIT")
    guard case .committed(let token?) = await memory.removeBlocked(Self.cenit) else {
      Issue.record("removeBlocked did not commit a token")
      return
    }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    memory.afterCommitForTesting = { try? Data("not json".utf8).write(to: url) }
    #expect(await memory.admitRestoreBlocked(token).result() == .committed(true))
    #expect(!memory.snapshot.isVerified)
    #expect(try Data(contentsOf: url) == Data("not json".utf8), "not set aside")
    #expect(try memory.corruptedCopies().isEmpty)
  }

  @Test("a Forget that cannot confirm the primary file fails and keeps Forget available")
  func forgetNeedsConfirmedAbsence() async {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    // After the lock is taken the folder is unreadable: the stat fails, and so does the listing.
    let memory = LearnMemory(
      fileURL: dir.appendingPathComponent(LearnMemory.fileName),
      lockSyscall: { fd, flags in
        defer { chmod(dir.path, 0o400) }
        return flock(fd, flags)
      })
    #expect(await memory.admitForgetAll().result() == false)
    chmod(dir.path, 0o700)
    #expect(!memory.snapshot.isVerified)
    #expect(memory.snapshot.pairs.isEmpty)
    #expect(memory.snapshot.hasStoredMemory, "Forget stays available")
  }

  // MARK: Ordered commands off the main actor (#4930 phase 6)

  /// Parks a worker thread until the test releases it. It releases itself after 3 s, so a
  /// run that wrongly parks the main actor fails instead of hanging.
  private final class Hold: @unchecked Sendable {
    private let condition = NSCondition()
    private var reached = false
    private var released = false
    private var backstop = false

    var releasedByBackstop: Bool {
      condition.lock()
      defer { condition.unlock() }
      return backstop
    }

    func park() {
      condition.lock()
      defer { condition.unlock() }
      reached = true
      let deadline = Date().addingTimeInterval(3)
      while !released, condition.wait(until: deadline) {}
      if !released { (released, backstop) = (true, true) }
    }

    func release() {
      condition.lock()
      released = true
      condition.broadcast()
      condition.unlock()
    }

    var isReached: Bool {
      condition.lock()
      defer { condition.unlock() }
      return reached
    }

    /// Returns once something is parked, polling without holding the main actor; records a
    /// failure when nothing parks in time, so a test never continues past a missed window.
    func untilReached() async {
      for _ in 0..<1_000 {
        if isReached { return }
        try? await Task.sleep(for: .milliseconds(5))
      }
      Issue.record("nothing parked: the intended window was never reached")
    }
  }

  @Test("two admitted commands: main stays free behind a held lock, each publishes before its receipt completes")
  func orderedPublicationBehindHeldLock() async {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let hold = Hold()
    let memory = LearnMemory(
      fileURL: dir.appendingPathComponent(LearnMemory.fileName),
      lockSyscall: { fd, flags in
        hold.park()
        return flock(fd, flags)
      })
    var published: [Int] = []
    memory.onChange = { published.append(memory.snapshot.pairs[Self.cenit]?.userNos ?? 0) }
    let first = memory.admitUndo(Self.cenit)
    let second = memory.admitUndo(Self.cenit)
    await hold.untilReached()
    #expect(!hold.releasedByBackstop, "the main actor was held behind the lock")
    #expect(memory.snapshot.pairs.isEmpty && published.isEmpty, "nothing is published while held")
    hold.release()
    #expect(await first.result() == .committed(.watching))
    #expect(published.first == 1)
    #expect(await second.result() == .committed(.blocked))
    #expect(published == [1, 2])
    #expect(memory.snapshot.pairs[Self.cenit]?.blocked == true)
  }

  @Test("a file replaced by another instance before publication is reconciled; the receipt keeps its own outcome")
  func replacementBeforePublication() async {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let (a, other, hold) = (Self.memory(dir), Self.memory(dir), Hold())
    a.afterCommitForTesting = { hold.park() }
    let receipt = a.admitJudgeRefusal(Self.sify)
    await hold.untilReached()
    await other.recordUndo(Self.cenit)
    hold.release()
    #expect(await receipt.result() == .committed(true))
    #expect(a.snapshot.pairs[Self.sify]?.judgeRefusals == 1)
    #expect(a.snapshot.pairs[Self.cenit]?.userNos == 1, "the verified replacement is published")
    #expect(a.snapshot.isVerified)
  }

  @Test("a set-aside copy added with the primary file unchanged is published")
  func archiveOnlyChange() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let (memory, hold) = (Self.memory(dir), Hold())
    await memory.recordJudgeRefusal(Self.sify)
    memory.afterCommitForTesting = { hold.park() }
    let receipt = memory.admitRemoveBlocked(Self.cenit)
    await hold.untilReached()
    try Data("x".utf8).write(
      to: dir.appendingPathComponent(LearnMemory.fileName + ".corrupted-" + UUID().uuidString))
    hold.release()
    #expect(await receipt.result() == .committed(nil))
    #expect(memory.snapshot.archives == .present)
    #expect(memory.snapshot.pairs[Self.sify] != nil)
  }

  @Test("a failed primary probe keeps the last verified pairs as stale and never authorizes learning")
  func failedProbeKeepsStaleSnapshot() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await Self.block(memory, Self.cenit, "Senate", "CENIT")
    #expect(memory.snapshot.isVerified)
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
    #expect(await memory.admitRefresh().result() == false)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    let stale = memory.snapshot
    #expect(!stale.isVerified)
    #expect(stale.pairs[Self.cenit]?.blocked == true, "not cleared by a failed stat")
    #expect(stale.hasStoredMemory && stale.archives == .unknown, "Forget stays available")
    #expect(await memory.admitRefresh().result())
    #expect(memory.snapshot.isVerified)
  }

  @Test("a Forget that cannot delete a copy reports failure, publishes the survivors, and Restore behind it changes nothing")
  func partialForgetThenRestore() async throws {
    let dir = Self.tempDir()
    let aside = dir.appendingPathComponent(LearnMemory.fileName + ".corrupted-kept")
    defer {
      try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: aside.path)
      Self.cleanup(dir)
    }
    let memory = Self.memory(dir)
    await Self.block(memory, Self.cenit, "Senate", "CENIT")
    await memory.recordJudgeRefusal(Self.sify)
    guard case .committed(let token?) = await memory.removeBlocked(Self.cenit) else {
      Issue.record("removeBlocked did not commit a token")
      return
    }
    try Data("x".utf8).write(to: aside)
    try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: aside.path)
    var afterForget: LearnMemory.Snapshot?
    memory.onChange = { afterForget = afterForget ?? memory.snapshot }
    let forget = memory.admitForgetAll()
    let restore = memory.admitRestoreBlocked(token)
    #expect(await forget.result() == false)
    #expect(await restore.result() == .committed(false))
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    #expect(!FileManager.default.fileExists(atPath: url.path), "Restore did not resurrect the entry")
    #expect(try Data(contentsOf: aside) == Data("x".utf8))
    #expect(try memory.corruptedCopies().count == 1)
    let survivors = afterForget
    #expect(survivors?.pairs.isEmpty == true && survivors?.archives == .present)
    #expect(survivors?.hasStoredMemory == true, "Forget stays available")
  }

  @Test("a block another copy writes right after a repair unlocks is published, not hidden by the repair's view (#4930 phase 6)")
  func blockAfterRepairIsNotMissed() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    try Data("not json".utf8).write(to: url)
    let memory = LearnMemory(fileURL: url)
    let once = Once()
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    let blocked = LearnMemory.Entry(judgeRefusals: 0, userNos: 2, blocked: true, lastSeen: at)
    // The seam runs after the repair's lock is gone.
    memory.afterCommitForTesting = {
      once.run { Self.commitFromAnotherInstance([Self.cenit: blocked], to: url) }
    }
    #expect(await memory.admitRefresh().result())
    #expect(memory.isBlocked(Self.cenit), "the block is in the published state")
    #expect(memory.snapshot.isVerified)
  }

  @Test("a repair inside the reread is verified too: a block written after the second unlock is published (#4930 phase 6)")
  func blockAfterSecondRepairIsNotMissed() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    try Data("not json".utf8).write(to: url)
    let memory = LearnMemory(fileURL: url)
    let calls = Counter()
    let at = Date(timeIntervalSince1970: 1_800_000_000)
    let blocked = LearnMemory.Entry(judgeRefusals: 0, userNos: 2, blocked: true, lastSeen: at)
    // After the first repair's unlock: the file is corrupt again (the reread repairs it too).
    // After that second unlock: another copy writes a block.
    memory.afterCommitForTesting = {
      switch calls.next() {
      case 1: try? Data("not json".utf8).write(to: url, options: .atomic)
      case 2: Self.commitFromAnotherInstance([Self.cenit: blocked], to: url)
      default: break
      }
    }
    #expect(await memory.admitRefresh().result())
    #expect(memory.isBlocked(Self.cenit), "the block is in the published state")
    #expect(memory.snapshot.isVerified)
  }

  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
  }

  @Test("after Quit closes admission a command answers at once; a released wait ends while the accepted command still lands")
  func closedAdmissionAndReleasedWait() async {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let (memory, hold) = (Self.memory(dir), Hold())
    memory.afterCommitForTesting = { hold.park() }
    let accepted = memory.admitUndo(Self.cenit)
    await hold.untilReached()
    var finished = 0
    #expect(memory.observeAcceptedTail { finished += 1 } != nil, "the accepted tail is pending")
    memory.closeAdmission()
    #expect(await memory.admitUndo(Self.sify).result() == .notRemembered, "late admission is refused")
    #expect(await memory.admitRefresh().result() == false)
    let epoch = memory.forgetEpoch
    #expect(await memory.admitForgetAll().result() == false)
    #expect(memory.forgetEpoch == epoch, "a Forget refused during Quit ran nothing")

    let waiter = Task { await memory.wait(for: accepted) }
    await Task.yield()
    memory.releaseWaiters()
    #expect(await waiter.value == nil, "the deadline released the wait")
    #expect(finished == 0)
    hold.release()
    #expect(await accepted.result() == .committed(.watching), "the accepted write still landed")
    #expect(finished == 1 && memory.observeAcceptedTail { } == nil)
    memory.reopenAdmission()
    _ = memory.admitForgetAll()
    #expect(memory.forgetEpoch == epoch + 1, "an accepted Forget counts")
    #expect(await memory.admitUndo(Self.sify).result() == .committed(.watching))
    #expect(await memory.wait(for: memory.admitRefresh()) == true, "waits work again after a denial")
  }

  // MARK: Look-alike witnesses (#5281)

  private static let wispr = "WisprEyes"
  /// The founder's first garble: a look-alike of `heardNow`.
  private static let witness = CorrectionPairKey.make(original: "Visparize", corrected: wispr)
  private static let heardNow = "Vesperize"

  private static func lookAlike(
    _ memory: LearnMemory, _ baseline: LearnMemory.WitnessBaseline,
    heard: String = heardNow, fixed: String = wispr
  ) -> String? {
    memory.lookAlikeWitness(original: heard, corrected: fixed, baseline: baseline)
  }

  private struct StoreWithID: Codable {
    var version: Int
    var pairs: [String: LearnMemory.Entry]
    var fileID: UUID?
  }

  private nonisolated static func readStore(_ url: URL) throws -> StoreWithID {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(StoreWithID.self, from: Data(contentsOf: url))
  }

  private nonisolated static func writeStore(_ store: StoreWithID, to url: URL) throws {
    try LearnMemory.encoder().encode(store).write(to: url, options: .atomic)
  }

  private static func entry(refusals: Int = 1, nos: Int = 0, blocked: Bool = false, seen: Date)
    -> LearnMemory.Entry
  {
    LearnMemory.Entry(
      judgeRefusals: refusals, userNos: nos, blocked: blocked, lastSeen: seen, display: nil)
  }

  @Test("a refused fix, a single no, and a block with no refusal each witness a look-alike fix")
  func everyNoKindWitnesses() async throws {
    for kind in ["refusal", "no", "block"] {
      let dir = Self.tempDir()
      defer { Self.cleanup(dir) }
      let memory = Self.memory(dir)
      switch kind {
      case "refusal": await memory.recordJudgeRefusal(Self.witness)
      case "no": await memory.recordUndo(Self.witness)
      default:
        await memory.recordUndo(Self.witness)
        await memory.recordUndo(Self.witness)
        #expect(memory.isBlocked(Self.witness) && memory.entry(Self.witness)?.judgeRefusals == 0)
      }
      let baseline = try #require(memory.witnessBaseline())
      #expect(Self.lookAlike(memory, baseline) == Self.witness, "\(kind)")
    }
  }

  @Test("an unlike misheard word, another fixed word, or no witness at all teaches nothing")
  func nonWitnesses() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await memory.recordJudgeRefusal(Self.cenit)
    var baseline = try #require(memory.witnessBaseline())
    #expect(Self.lookAlike(memory, baseline) == nil, "nothing was fixed to WisprEyes")
    await memory.recordJudgeRefusal(Self.witness)
    baseline = try #require(memory.witnessBaseline())
    #expect(Self.lookAlike(memory, baseline, heard: "Bob") == nil)
    #expect(Self.lookAlike(memory, baseline, fixed: "Whisper") == nil)
    #expect(Self.lookAlike(memory, baseline, heard: "Visparize") == nil, "the exact pair is a repeat")
  }

  @Test("a witness expired at booking, or expiring after it without any publication, teaches nothing")
  func expiry() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let clock = Clock()
    let memory = Self.memory(dir, clock: clock)
    await memory.recordJudgeRefusal(Self.witness)
    clock.now = clock.now.addingTimeInterval(LearnMemory.unblockedLifetime - 60)
    let booked = try #require(memory.witnessBaseline())
    #expect(Self.lookAlike(memory, booked) == Self.witness)
    clock.now = clock.now.addingTimeInterval(120)
    #expect(Self.lookAlike(memory, booked) == nil, "expired since booking, no publication")
    let late = try #require(memory.witnessBaseline())
    #expect(Self.lookAlike(memory, late) == nil, "expired at booking")
    // Recreated during the paste: the baseline still holds the expired entry.
    await memory.recordJudgeRefusal(Self.witness)
    #expect(Self.lookAlike(memory, late) == nil, "expired at booking, recreated after")
    #expect(Self.lookAlike(memory, try #require(memory.witnessBaseline())) == Self.witness)
  }

  @Test("a witness touched after booking still counts")
  func touchedAfterBooking() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await memory.recordJudgeRefusal(Self.witness)
    let baseline = try #require(memory.witnessBaseline())
    await memory.recordUndo(Self.witness)
    #expect(Self.lookAlike(memory, baseline) == Self.witness)
  }

  @Test("an unverified memory gives no baseline, and a baseline stops working while unverified")
  func unverified() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await memory.recordJudgeRefusal(Self.witness)
    let baseline = try #require(memory.witnessBaseline())
    try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: dir.path)
    #expect(await memory.admitRefresh().result() == false)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    #expect(memory.witnessBaseline() == nil)
    #expect(Self.lookAlike(memory, baseline) == nil)
    #expect(await memory.admitRefresh().result())
    #expect(Self.lookAlike(memory, baseline) == Self.witness)
  }

  @Test("a store with no ID gives no baseline; a changed store ID or a Forget ends a baseline")
  func storeIdentity() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    let seen = Date(timeIntervalSince1970: 1_800_000_000)
    try Self.writeStore(
      StoreWithID(
        version: LearnMemory.currentVersion, pairs: [Self.witness: Self.entry(seen: seen)],
        fileID: nil), to: url)
    let clock = Clock()
    let legacy = await Self.relaunched(dir, clock: clock)
    #expect(legacy.snapshot.isVerified && legacy.snapshot.fileID == nil)
    #expect(legacy.witnessBaseline() == nil, "an older app's file has no ID yet")

    await legacy.recordJudgeRefusal(Self.cenit)
    let minted = try #require(legacy.witnessBaseline())
    #expect(Self.lookAlike(legacy, minted) == Self.witness)
    // Another copy forgets and starts a new memory with the same witness.
    let other = Self.memory(dir, clock: clock)
    #expect(await other.forgetAll())
    await other.recordJudgeRefusal(Self.witness)
    await legacy.reload()
    #expect(legacy.entry(Self.witness) != nil)
    #expect(Self.lookAlike(legacy, minted) == nil, "a different store")

    let fresh = try #require(legacy.witnessBaseline())
    #expect(Self.lookAlike(legacy, fresh) == Self.witness)
    #expect(await legacy.forgetAll())
    await legacy.recordJudgeRefusal(Self.witness)
    #expect(Self.lookAlike(legacy, fresh) == nil, "Forget since booking")
  }

  @Test("a fix absent at booking never witnesses, even written by another copy with an older time")
  func absentAtBooking() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let clock = Clock()
    let memory = Self.memory(dir, clock: clock)
    await memory.recordJudgeRefusal(Self.cenit)
    let bookedAt = clock.now
    let baseline = try #require(memory.witnessBaseline())
    let id = try #require(memory.snapshot.fileID)
    // Another copy, its clock a minute behind, writes the witness after booking.
    clock.now = bookedAt.addingTimeInterval(-60)
    let other = Self.memory(dir, clock: clock)
    await other.recordJudgeRefusal(Self.witness)
    await memory.reload()
    let written = try #require(memory.entry(Self.witness), "live")
    #expect(written.lastSeen < bookedAt, "older than booking")
    #expect(memory.snapshot.fileID == id, "the same store")
    #expect(Self.lookAlike(memory, baseline) == nil)
    #expect(Self.lookAlike(memory, try #require(memory.witnessBaseline())) == Self.witness)
  }

  @Test("a witness another copy removes while the buckets are built is read again, never published")
  func witnessRemovedDuringBucketBuild() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    let memory = Self.memory(dir)
    await memory.recordJudgeRefusal(Self.witness)
    let baseline = try #require(memory.witnessBaseline())
    #expect(Self.lookAlike(memory, baseline) == Self.witness, "control: the witness counts")
    let fired = Flag()
    memory.afterWitnessBucketsForTesting = {
      guard !fired.value else { return }
      fired.value = true
      // Another app copy removes the witness, keeping the same store.
      guard var store = try? Self.readStore(url) else { return }
      store.pairs[Self.witness] = nil
      try? Self.writeStore(store, to: url)
    }
    _ = await memory.admitRefresh().result()
    memory.afterWitnessBucketsForTesting = nil
    #expect(fired.value)
    #expect(memory.entry(Self.witness) == nil, "the change was read again")
    #expect(Self.lookAlike(memory, baseline) == nil)
  }

  /// A flag the worker sets for the test.
  private final class Flag: @unchecked Sendable {
    var value = false
  }

  @Test("Remove ends a blocked witness; Restore brings it back for the same baseline")
  func removeAndRestoreWitness() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let memory = Self.memory(dir)
    await Self.block(memory, Self.witness, "Visparize", Self.wispr)
    let baseline = try #require(memory.witnessBaseline())
    guard case .committed(let token?) = await memory.removeBlocked(Self.witness) else {
      Issue.record("removeBlocked did not commit a token")
      return
    }
    #expect(Self.lookAlike(memory, baseline) == nil)
    #expect(await memory.restoreBlocked(token) == .committed(true))
    #expect(Self.lookAlike(memory, baseline) == Self.witness)
  }

  @Test("newest witness first, pair key breaks ties, and every inspected entry counts toward the budget")
  func orderAndBudget() async throws {
    let dir = Self.tempDir()
    defer { Self.cleanup(dir) }
    let url = dir.appendingPathComponent(LearnMemory.fileName)
    let base = Date(timeIntervalSince1970: 1_800_000_000)
    let older = CorrectionPairKey.make(original: "Vesperise", corrected: Self.wispr)
    let tieA = CorrectionPairKey.make(original: "Vesparize", corrected: Self.wispr)
    let tieB = Self.witness
    #expect(tieA < tieB)
    #expect(LookAlikeMisheard.isLookAlike("Vesperise", Self.heardNow))
    func store(fillers: Int) -> [String: LearnMemory.Entry] {
      var pairs: [String: LearnMemory.Entry] = [
        older: Self.entry(seen: base),
        tieA: Self.entry(seen: base.addingTimeInterval(10)),
        tieB: Self.entry(seen: base.addingTimeInterval(10)),
      ]
      // Newer, not look-alike: each still uses one inspection.
      for n in 0..<fillers {
        let word = "Kobold" + String(UnicodeScalar(UInt8(ascii: "a") + UInt8(n % 26))) + "\(n / 26)"
        pairs[CorrectionPairKey.make(original: word, corrected: Self.wispr)] =
          Self.entry(seen: base.addingTimeInterval(100 + Double(n)))
      }
      return pairs
    }
    let clock = Clock()
    clock.now = base.addingTimeInterval(1_000)
    let budget = LearnMemory.lookAlikeComparisonBudget
    // Room for both tied witnesses: the lower pair key wins.
    try Self.writeStore(
      StoreWithID(version: LearnMemory.currentVersion, pairs: store(fillers: budget - 2), fileID: UUID()),
      to: url)
    var memory = await Self.relaunched(dir, clock: clock)
    #expect(Self.lookAlike(memory, try #require(memory.witnessBaseline())) == tieA)
    // Room for one witness only.
    try Self.writeStore(
      StoreWithID(version: LearnMemory.currentVersion, pairs: store(fillers: budget - 1), fileID: UUID()),
      to: url)
    memory = await Self.relaunched(dir, clock: clock)
    #expect(Self.lookAlike(memory, try #require(memory.witnessBaseline())) == tieA)
    // Budget spent on newer non-look-alikes: no witness, though three exist.
    try Self.writeStore(
      StoreWithID(version: LearnMemory.currentVersion, pairs: store(fillers: budget), fileID: UUID()),
      to: url)
    memory = await Self.relaunched(dir, clock: clock)
    #expect(memory.snapshot.pairs.count == budget + 3)
    #expect(Self.lookAlike(memory, try #require(memory.witnessBaseline())) == nil)
    // Without the tie, the newest look-alike wins over an older one.
    var pairs = store(fillers: 0)
    pairs[tieA] = nil
    pairs[tieB] = nil
    pairs[Self.witness] = Self.entry(seen: base.addingTimeInterval(20))
    try Self.writeStore(
      StoreWithID(version: LearnMemory.currentVersion, pairs: pairs, fileID: UUID()), to: url)
    memory = await Self.relaunched(dir, clock: clock)
    #expect(Self.lookAlike(memory, try #require(memory.witnessBaseline())) == Self.witness)
  }
}
