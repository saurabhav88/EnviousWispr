import EnviousWisprCore
import EnviousWisprLocalPolish
import Foundation
import Observation

/// #4525: the live "memory in use" figure behind the EG-1 size cards' bar and heading.
///
/// Owned as `@State` by the view that draws both the heading and the cards, and driven by that
/// view's `.task`, so it samples only while the EG-1 section is mounted and stops when SwiftUI
/// cancels the task (plan #4525 §3.2). One read immediately, then one every two seconds, the
/// cadence Activity Monitor and Stats use. A hidden window (occluded or minimized) skips the
/// read but keeps the wake-up, and reads at once on the first tick it is visible again.
///
/// The exact readings drive the fit warnings, including changes too small to alter the
/// rounded GB labels. An unchanged reading needs no redraw.
@MainActor
@Observable
final class MacMemorySampler {
  static let interval: Duration = .seconds(2)

  /// Bytes in use now; nil before the first read or when the last read failed.
  private(set) var usedBytes: UInt64?
  typealias ModelFootprint = (model: LocalPolishModelID, bytes: UInt64)
  private(set) var modelFootprint: ModelFootprint?
  typealias Activity = [EGOneSize: LocalPolishRuntime.ServerActivity]
  private(set) var activity: Activity = [:]

  @ObservationIgnored private let read: @MainActor () -> UInt64?
  @ObservationIgnored private let readModel: @MainActor () -> ModelFootprint?
  @ObservationIgnored private let readActivity: @MainActor () -> Activity
  @ObservationIgnored private let isVisible: @MainActor () -> Bool
  @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

  init(
    read: @escaping @MainActor () -> UInt64? = { MacMemoryReader.usedBytes() },
    readModel: @escaping @MainActor () -> ModelFootprint? = { nil },
    readActivity: @escaping @MainActor () -> Activity = { [:] },
    isVisible: @escaping @MainActor () -> Bool,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.read = read
    self.readModel = readModel
    self.readActivity = readActivity
    self.isVisible = isVisible
    self.sleep = sleep
  }

  /// One step: read if visible, publish if the shown value changed.
  func tick() {
    guard isVisible() else { return }
    let bytes = read()
    let model = bytes == nil ? nil : readModel()
    // Use the lifecycle from this sample when interpreting its bytes. In particular, an
    // intervening stop cannot turn an old Mac total into a new, unreduced baseline.
    let sampledActivity = readActivity()
    if activity != sampledActivity { activity = sampledActivity }
    if modelFootprint?.model != model?.model || modelFootprint?.bytes != model?.bytes {
      modelFootprint = model
    }
    if usedBytes != bytes { usedBytes = bytes }
  }

  /// Ticks now, then every `interval`, until the calling task is cancelled.
  func run() async {
    while !Task.isCancelled {
      tick()
      do { try await sleep(Self.interval) } catch { return }
    }
  }

}
