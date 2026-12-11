import AppKit

/// Reports running-app pid differences between main-queue snapshots (#5307).
///
/// The `runningApplications` KVO callout only enqueues. Reading `runningApplications` inside that
/// callout crashed when several apps quit at once (`removeApplication:` → watcher →
/// `objc_retain`). A later main-queue snapshot reports what changed since the previous one, so
/// several changes may arrive together, and a process that starts and ends between two snapshots
/// is not reported. AppKit unwind and snapshot validity are not verified.
@MainActor
final class RunningApplicationsWatch {
  private let read: @MainActor () -> Set<pid_t>
  private let subscribe: @MainActor (@escaping @Sendable () -> Void) -> AnyObject
  private let onChange: @MainActor (_ previous: Set<pid_t>, _ now: Set<pid_t>) -> Void
  private var seen: Set<pid_t> = []
  /// Held for the watch's lifetime; releasing it ends the KVO subscription.
  private var observation: AnyObject?

  /// Watches the pids of running apps that `matching` accepts.
  convenience init(
    matching: @escaping @MainActor (NSRunningApplication) -> Bool,
    onChange: @escaping @MainActor (_ previous: Set<pid_t>, _ now: Set<pid_t>) -> Void
  ) {
    self.init(
      read: {
        Set(NSWorkspace.shared.runningApplications.filter(matching).map(\.processIdentifier))
      },
      subscribe: { callout in
        // `@Sendable`: KVO may call this on any thread, so it must not assume the main actor.
        NSWorkspace.shared.observe(\.runningApplications, options: []) { @Sendable _, _ in
          callout()
        }
      },
      onChange: onChange)
  }

  /// `read` and `subscribe` replace the workspace in tests.
  init(
    read: @escaping @MainActor () -> Set<pid_t>,
    subscribe: @escaping @MainActor (@escaping @Sendable () -> Void) -> AnyObject,
    onChange: @escaping @MainActor (_ previous: Set<pid_t>, _ now: Set<pid_t>) -> Void
  ) {
    self.read = read
    self.subscribe = subscribe
    self.onChange = onChange
  }

  /// Takes the first snapshot, then subscribes. Call once.
  func start() {
    seen = read()
    // The stored observation retains this callout, so it holds the watch weakly.
    observation = subscribe { @Sendable [weak self] in
      DispatchQueue.main.async { [weak self] in self?.refresh() }
    }
  }

  private func refresh() {
    let now = read()
    if now != seen { onChange(seen, now) }
    seen = now
  }
}
