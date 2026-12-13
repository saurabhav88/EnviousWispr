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
@MainActor
final class RunningApplicationsWatch {
  /// Takes a snapshot on the main queue and returns the matching work for the background queue.
  typealias Read = @MainActor () -> @Sendable () -> Set<pid_t>

  private let read: Read
  private let subscribe: @MainActor (@escaping @Sendable () -> Void) -> AnyObject
  private let onChange: @MainActor (_ previous: Set<pid_t>, _ now: Set<pid_t>) -> Void
  private let matchQueue: DispatchQueue
  /// `nil` until the start snapshot's match returns.
  private var seen: Set<pid_t>?
  /// Held for the watch's lifetime; releasing it ends the KVO subscription.
  private var observation: AnyObject?

  /// Watches the pids of running apps that `matching` accepts. `matching` runs off the main queue.
  convenience init(
    matching: @escaping @Sendable (NSRunningApplication) -> Bool,
    onChange: @escaping @MainActor (_ previous: Set<pid_t>, _ now: Set<pid_t>) -> Void
  ) {
    self.init(
      read: {
        let apps = NSWorkspace.shared.runningApplications
        return { Set(apps.filter(matching).map(\.processIdentifier)) }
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
  private func match(_ work: @escaping @Sendable () -> Set<pid_t>) {
    matchQueue.async { [weak self] in
      let now = work()
      DispatchQueue.main.async { [weak self] in self?.receive(now) }
    }
  }

  private func receive(_ now: Set<pid_t>) {
    guard let previous = seen else {
      seen = now
      return
    }
    if now != previous { onChange(previous, now) }
    seen = now
  }
}
