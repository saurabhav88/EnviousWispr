import AppKit

/// Reports running-app pid differences between main-queue snapshots (#5307).
///
/// The `runningApplications` KVO callout only enqueues. Reading `runningApplications` inside that
/// callout crashed when several apps quit at once (`removeApplication:` → watcher →
/// `objc_retain`). A later main-queue snapshot reports what changed since the previous one, so
/// several changes may arrive together, and a process that starts and ends between two snapshots
/// is not reported. AppKit unwind and snapshot validity are not verified.
///
/// The main queue only copies the list. Matching (for example `bundleIdentifier`) runs on a serial
/// background queue: for an app not yet asked, `bundleIdentifier` waits on a synchronous
/// LaunchServices reply, which froze the main thread 5 s+ in production (ENVIOUSWISPR-J1, #4604).
/// `NSRunningApplication` is `Sendable` and documents its properties as returned atomically. Results
/// come back to the main queue in snapshot order.
///
/// Delayed matching opens a gap: an app that quits after the snapshot but before its match can
/// answer `bundleIdentifier` with `nil` (seen in Codex review on macOS). Such a pid is kept as
/// unclassified, and when a later snapshot no longer lists it, it is reported as a possible exit
/// (added to `previous` only, so it never looks like a launch). An app that has no bundle ID at all
/// is therefore also reported once when it quits; consumers of exits must tolerate that.
@MainActor
final class RunningApplicationsWatch {
  /// One snapshot's match: every listed pid, the matching ones, and those whose bundle ID read
  /// `nil` (not classified).
  struct Match: Sendable, Equatable {
    var all: Set<pid_t>
    var matched: Set<pid_t>
    var unclassified: Set<pid_t> = []
  }

  /// Takes a snapshot on the main queue and returns the matching work for the background queue.
  typealias Read = @MainActor () -> @Sendable () -> Match

  private let read: Read
  private let subscribe: @MainActor (@escaping @Sendable () -> Void) -> AnyObject
  private let onChange: @MainActor (_ previous: Set<pid_t>, _ now: Set<pid_t>) -> Void
  private let matchQueue: DispatchQueue
  /// `nil` until the start snapshot's match returns.
  private var seen: Set<pid_t>?
  /// Pids whose bundle ID read `nil` in the latest match.
  private var unclassified: Set<pid_t> = []
  /// Held for the watch's lifetime; releasing it ends the KVO subscription.
  private var observation: AnyObject?

  /// Watches the pids of running apps with `bundleIdentifier`, except `excluding`. The bundle ID
  /// is read off the main queue.
  convenience init(
    bundleIdentifier: String,
    excluding: pid_t? = nil,
    onChange: @escaping @MainActor (_ previous: Set<pid_t>, _ now: Set<pid_t>) -> Void
  ) {
    self.init(
      read: {
        let apps = NSWorkspace.shared.runningApplications
        return {
          var match = Match(all: [], matched: [])
          for app in apps {
            let pid = app.processIdentifier
            guard pid != excluding else { continue }
            match.all.insert(pid)
            switch app.bundleIdentifier {
            case bundleIdentifier?: match.matched.insert(pid)
            case nil: match.unclassified.insert(pid)
            default: break
            }
          }
          return match
        }
      },
      subscribe: { callout in
        // `@Sendable`: KVO may call this on any thread, so it must not assume the main actor.
        NSWorkspace.shared.observe(\.runningApplications, options: []) { @Sendable _, _ in
          callout()
        }
      },
      onChange: onChange)
  }

  /// `read`, `subscribe` and `matchQueue` replace the workspace in tests. `matchQueue` must be
  /// serial so results keep snapshot order.
  init(
    read: @escaping Read,
    subscribe: @escaping @MainActor (@escaping @Sendable () -> Void) -> AnyObject,
    onChange: @escaping @MainActor (_ previous: Set<pid_t>, _ now: Set<pid_t>) -> Void,
    matchQueue: DispatchQueue = DispatchQueue(
      label: "com.enviouswispr.running-applications-watch", qos: .utility)
  ) {
    self.read = read
    self.subscribe = subscribe
    self.onChange = onChange
    self.matchQueue = matchQueue
  }

  /// Takes the first snapshot, then subscribes. Call once.
  func start() {
    let first = read()
    // The stored observation retains this callout, so it holds the watch weakly.
    observation = subscribe { @Sendable [weak self] in
      DispatchQueue.main.async { [weak self] in self?.refresh() }
    }
    match(first)
  }

  private func refresh() {
    match(read())
  }

  /// Runs `work` on the serial queue and hands its result back to the main queue. Both queues are
  /// FIFO, so results arrive in the order their snapshots were taken.
  private func match(_ work: @escaping @Sendable () -> Match) {
    matchQueue.async { [weak self] in
      let now = work()
      DispatchQueue.main.async { [weak self] in self?.receive(now) }
    }
  }

  private func receive(_ match: Match) {
    let now = match.matched
    let gone = unclassified.subtracting(match.all)
    // A pid still listed is either classified now or still in `match.unclassified`.
    unclassified = match.unclassified
    guard let seen else {
      self.seen = now
      return
    }
    let previous = seen.union(gone)
    if now != previous { onChange(previous, now) }
    self.seen = now
  }
}
