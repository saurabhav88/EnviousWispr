import EnviousWisprCore
import Foundation

/// #2787 — persists the latest `TranscriptionCheckpoint` for the take in
/// flight, so the NEXT launch can report where a take was when this process
/// died. Metadata only (`TranscriptionCheckpoint`); one file; overwritten per
/// stage; deleted on every terminal the app lives to see.
///
/// Why disk and not a Sentry event at quit: a Force Quit is SIGKILL and no
/// code in the dying process runs, so anything worth reporting has to be on
/// disk before the step that might never return. The write is a few hundred
/// bytes via temp file + rename, at most six times per take.
///
/// #4930: writes and removals are queued on one private serial queue instead
/// of running on the caller (the kernel calls this on the main actor, and a
/// slow disk froze the app there, ENVIOUSWISPR-AX). Each event updates the
/// mirror and queues its file work under one lock, so files land in submission
/// order and a clear can never be overtaken by an earlier mark. If the main
/// thread hangs, the queue keeps writing. The launch read (`takeOrphan`) waits
/// on the same queue with `sync`. Limits: a force quit within the queue latency
/// of a mark can leave no or an older checkpoint, and within the latency of a
/// clear can leave a stale one that the next launch reports once; the same
/// holds after a normal quit if `drainForTermination` times out.
///
/// `current` is the in-memory mirror for the graceful-quit path
/// (`TelemetryService.FlushContext`), where the process is still alive.
public final class TranscriptionCheckpointStore: @unchecked Sendable {
  public static let fileName = "transcription_checkpoint.json"

  /// The production file name is scoped by bundle id, because
  /// `AppConstants.appSupportURL` is ONE directory shared by the shipped app
  /// and the dev build (measured: `custom-words.json` and `audio_recovery/`
  /// already live there for both). An unscoped file would let a dev take's
  /// checkpoint be reported as an interruption by the shipped app's next
  /// launch, and vice versa. Spools avoid this by carrying a session id per
  /// file; this single file carries the bundle id in its name instead.
  public static func fileName(forBundleID bundleID: String?) -> String {
    guard let bundleID, !bundleID.isEmpty else { return fileName }
    return "transcription_checkpoint.\(bundleID).json"
  }

  private let fileURL: URL
  private let lock = NSLock()
  private var mirror: TranscriptionCheckpoint?
  /// Every file write, removal and orphan read runs here, in submission order.
  private let ioQueue = DispatchQueue(label: "com.enviouswispr.transcription-checkpoint", qos: .utility)

  /// The production store, in the app's support directory, scoped to this bundle.
  public convenience init() {
    self.init(
      directory: AppConstants.appSupportURL,
      fileName: Self.fileName(forBundleID: Bundle.main.bundleIdentifier))
  }

  /// Tests inject a private directory (and may keep the unscoped name).
  public init(directory: URL, fileName: String = TranscriptionCheckpointStore.fileName) {
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    fileURL = directory.appendingPathComponent(fileName)
  }

  /// The checkpoint most recently applied in THIS process (the in-memory mirror; its file
  /// write may still be queued), or nil.
  public var current: TranscriptionCheckpoint? {
    lock.withLock { mirror }
  }

  /// Applies one kernel event: `.mark` writes (or overwrites) the checkpoint,
  /// `.clear` removes it. Best-effort: a write failure is logged by the caller
  /// only through the absence of a later report, never surfaced to the user.
  public func apply(_ event: TranscriptionCheckpointEvent, now: Date = Date()) {
    switch event {
    case .mark(let takeID, let backend, let stage, let chunksScheduled, let model):
      let checkpoint = TranscriptionCheckpoint(
        takeID: takeID, backend: backend, stage: stage, stageEnteredAt: now,
        chunksScheduled: chunksScheduled, appVersion: AppConstants.appVersion, model: model)
      lock.withLock {
        mirror = checkpoint
        enqueueWrite(checkpoint)
      }
    case .updateModel(let takeID, let model):
      lock.withLock {
        guard let current = mirror, current.takeID == takeID else { return }
        let next = TranscriptionCheckpoint(
          takeID: current.takeID, backend: current.backend, stage: current.stage,
          stageEnteredAt: current.stageEnteredAt, chunksScheduled: current.chunksScheduled,
          appVersion: current.appVersion, model: model)
        mirror = next
        enqueueWrite(next)
      }
    case .clear:
      let fileURL = fileURL
      lock.withLock {
        mirror = nil
        ioQueue.async { try? FileManager.default.removeItem(at: fileURL) }
      }
    }
  }

  /// A checkpoint left by a PREVIOUS process, consumed exactly once: the file
  /// is deleted BEFORE the read is returned, so a report can never repeat
  /// across launches. Returns nil when there is none, when deletion fails
  /// (nothing may be reported that could be reported again), or when the file
  /// cannot be decoded (a corrupt or foreign file is deleted too).
  public func takeOrphan() -> TranscriptionCheckpoint? {
    ioQueue.sync { readAndConsumeOrphan() }
  }

  /// Waits, at most `timeout`, for queued file work (a pending clear above all) to land before a
  /// normal quit. Returns `false` when the deadline passed with work still queued; then a take
  /// that completed just before the quit can be reported once as interrupted at the next launch.
  @discardableResult
  public func drainForTermination(timeout: TimeInterval = 1) -> Bool {
    let done = DispatchSemaphore(value: 0)
    ioQueue.async { done.signal() }
    return done.wait(timeout: .now() + max(0, min(timeout, 10))) == .success
  }

  /// Tests: returns once every file operation queued so far has run.
  package func waitForPendingWritesForTesting() {
    ioQueue.sync {}
  }

  /// Tests: decodes the file without consuming it.
  package func peekForTesting() -> TranscriptionCheckpoint? {
    ioQueue.sync {
      guard let data = try? Data(contentsOf: fileURL) else { return nil }
      return try? Self.decoder.decode(TranscriptionCheckpoint.self, from: data)
    }
  }

  /// Tests: runs `block` on the file queue, behind everything queued so far.
  package func enqueueOnFileQueueForTesting(_ block: @escaping @Sendable () -> Void) {
    ioQueue.async(execute: block)
  }

  private func readAndConsumeOrphan() -> TranscriptionCheckpoint? {
    guard let data = try? Data(contentsOf: fileURL) else { return nil }
    // Consume FIRST: a checkpoint whose deletion failed must not be reported,
    // or the same orphan is reported again at every launch until it succeeds.
    do {
      try FileManager.default.removeItem(at: fileURL)
    } catch {
      return nil
    }
    return try? Self.decoder.decode(TranscriptionCheckpoint.self, from: data)
  }

  /// Call with `lock` held, so queue order matches mirror order.
  private func enqueueWrite(_ checkpoint: TranscriptionCheckpoint) {
    let fileURL = fileURL
    ioQueue.async { Self.write(checkpoint, to: fileURL) }
  }

  private static func write(_ checkpoint: TranscriptionCheckpoint, to fileURL: URL) {
    guard let data = try? encoder.encode(checkpoint) else { return }
    let tmp = fileURL.appendingPathExtension("tmp-\(UUID().uuidString)")
    do {
      try data.write(to: tmp, options: [.atomic])
      _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
    } catch {
      try? FileManager.default.removeItem(at: tmp)
    }
  }

  private static let encoder: JSONEncoder = {
    let e = JSONEncoder()
    e.dateEncodingStrategy = .iso8601
    return e
  }()

  private static let decoder: JSONDecoder = {
    let d = JSONDecoder()
    d.dateDecodingStrategy = .iso8601
    return d
  }()
}
