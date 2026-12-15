import AppKit

/// Says whether another process with this app's bundle ID runs, and signals when such a copy exits
/// (#5167, #5419).
///
/// Every copy a check finds gets a kernel process-exit source, so whatever that check deferred is
/// told when the copy is gone. A copy that starts and exits between two checks is not reported: it
/// deferred nothing.
///
/// Never observe `NSWorkspace.runningApplications` for this. While that list is observed, reading it
/// on another thread (call detection does) crashed the app, also when the observer itself never read
/// it (ENVIOUSWISPR-K9; reproduced on macOS 27.3). This app is `LSUIElement`, and such an app was
/// measured (macOS 27.3) to leave the list without a termination notification.
@MainActor
final class AppCopyExitWatch {
  private let listedPIDs: @Sendable () -> [pid_t]
  private var sources: [pid_t: any DispatchSourceProcess] = [:]
  private var onExit: (@Sendable () -> Void)?

  /// `listedPIDs` runs off the main thread: matching a bundle ID can wait on LaunchServices for
  /// seconds (ENVIOUSWISPR-J1, #4604).
  init(listedPIDs: @escaping @Sendable () -> [pid_t]) {
    self.listedPIDs = listedPIDs
  }

  convenience init(bundleIdentifier: String) {
    self.init(listedPIDs: {
      NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        .filter { !$0.isTerminated }.map(\.processIdentifier)
    })
  }

  /// Sets the one handler told about each observed exit.
  func observeExits(_ handler: @escaping @Sendable () -> Void) {
    onExit = handler
  }

  /// True while another listed copy is alive. Watches each one it finds.
  func otherCopyRunning() async -> Bool {
    let listedPIDs = listedPIDs
    let listed = await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .utility).async { continuation.resume(returning: listedPIDs()) }
    }
    let me = ProcessInfo.processInfo.processIdentifier
    // AppKit still lists a copy at the moment its exit source fires (measured, macOS 27.3). Asking
    // the kernel keeps the pass that exit starts from deferring to a dead copy, with no later signal.
    let alive = listed.filter { $0 != me && (kill($0, 0) == 0 || errno == EPERM) }
    alive.forEach(watch)
    return !alive.isEmpty
  }

  private func watch(_ pid: pid_t) {
    guard sources[pid] == nil else { return }
    // A source made for a pid that is already gone still fires (measured, macOS 27.3).
    let source = DispatchSource.makeProcessSource(
      identifier: pid, eventMask: .exit, queue: .main)
    source.setEventHandler { [weak self] in
      MainActor.assumeIsolated { self?.exited(pid) }
    }
    sources[pid] = source
    source.resume()
  }

  private func exited(_ pid: pid_t) {
    guard let source = sources.removeValue(forKey: pid) else { return }
    source.cancel()
    onExit?()
  }
}
