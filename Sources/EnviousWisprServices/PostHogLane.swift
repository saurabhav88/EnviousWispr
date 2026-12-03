import Foundation
import PostHog

/// #4930: the one serial lane every app-owned PostHog SDK call passes through, in program order.
///
/// posthog-ios writes each captured event to its disk queue on the CALLER's thread
/// (`PostHogFileBackedQueue.add` inside `itemsLock`; the SDK's own `PostHogQueue.add` comment says
/// main-thread callers "should be aware"). `TelemetryService` is `@MainActor`, so a slow or
/// contended disk froze dictation start and paste (Sentry `App Hanging`, e.g. ENVIOUSWISPR-BM,
/// -CS, -9J). Captures and the flush request now run here instead.
///
/// One FIFO queue, not a task per event: SDK lifecycle calls (setup, close) share it, so an event
/// issued while Usage Metrics is OFF always reaches the stopped SDK before a later setup, exactly
/// as on the main thread before. The event timestamp is taken at the call, so rows keep the time
/// the user acted, not the time the lane ran.
final class PostHogLane: Sendable {
  /// The SDK calls the lane makes, as closures so a test can run an isolated lane against a fake.
  struct SDK: Sendable {
    let capture:
      @Sendable (_ event: String, _ properties: [String: Any]?, _ timestamp: Date) -> Void
    let flush: @Sendable () -> Void

    fileprivate static let live = SDK(
      capture: { event, properties, timestamp in
        PostHogSDK.shared.capture(
          event, distinctId: nil, properties: properties, userProperties: nil,
          userPropertiesSetOnce: nil, groups: nil, timestamp: timestamp)
      },
      flush: { PostHogSDK.shared.flush() })
  }

  static let shared = PostHogLane(
    label: "com.enviouswispr.posthog-lane", sdk: .live, clock: { Date() })

  private let queue: DispatchQueue
  private let sdk: SDK
  private let clock: @Sendable () -> Date

  init(label: String, sdk: SDK, clock: @escaping @Sendable () -> Date) {
    queue = DispatchQueue(label: label, qos: .utility)
    self.sdk = sdk
    self.clock = clock
  }

  /// Stamps the time now, then queues the SDK capture. Never waits.
  func capture(_ event: String, properties: [String: Any]? = nil) {
    let timestamp = clock()
    let payload = PostHogLaneProperties(value: properties)
    let sdk = sdk
    queue.async { sdk.capture(event, payload.value, timestamp) }
  }

  /// Queues the SDK's delivery request behind every earlier capture. Never waits.
  func flush() {
    let sdk = sdk
    queue.async { sdk.flush() }
  }

  /// Queues SDK lifecycle work that needs no result (Usage Metrics OFF `close`). Never waits.
  func async(_ body: @escaping @Sendable () -> Void) {
    queue.async(execute: body)
  }

  /// Runs SDK lifecycle work whose result the caller needs (setup, opt-out read, distinct id),
  /// after every earlier queued call. The caller waits; GCD may run `body` on the calling thread.
  func sync<T>(_ body: () throws -> T) rethrows -> T {
    try queue.sync(execute: body)
  }
}

/// Carries capture properties from the caller to the lane.
///
/// `@unchecked Sendable` justification (single-touch handoff): the dictionary is built by the
/// caller, wrapped once, read once on the lane and never mutated. Every `TelemetryService` capture
/// builds it from value types only (`String`, numbers, `Bool`, and arrays or dictionaries of
/// those). Never put a reference-type value in capture properties: the lane reads it on another
/// thread.
private struct PostHogLaneProperties: @unchecked Sendable {
  let value: [String: Any]?
}
